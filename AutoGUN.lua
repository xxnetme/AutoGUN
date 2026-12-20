script_name("AutoGUN")
script_version("4.4.16")

local VERSION = "4.4.16"
script_author("timmu")

require "lib.moonloader"

local sampev = require "lib.samp.events"
local inicfg = require "inicfg"

-- GitHub auto-update: public raw files; no token is needed.
local UPDATE_VERSION_URL = "https://raw.githubusercontent.com/xxnetme/AutoGUN/main/version.txt"
local UPDATE_CHECKSUM_URL = "https://raw.githubusercontent.com/xxnetme/AutoGUN/main/checksum.txt"
local UPDATE_SCRIPT_URL = "https://raw.githubusercontent.com/xxnetme/AutoGUN/main/AutoGUN.lua"
local UPDATE_CHECK_DELAY_MS = 5000
local UPDATE_TMP_SUFFIX = ".autogun-update.tmp"
local UPDATE_CHECKSUM_TMP = "autogun-checksum.tmp"
local UPDATE_MIN_SIZE = 1024
local UPDATE_MAX_SIZE = 1024 * 1024

local function versionParts(value)
    local parts = {}
    for part in tostring(value or ""):gmatch("(%d+)") do
        parts[#parts + 1] = tonumber(part)
    end
    return parts
end

local function versionIsNewer(remote, current)
    local a, b = versionParts(remote), versionParts(current)
    for i = 1, math.max(#a, #b) do
        local av, bv = a[i] or 0, b[i] or 0
        if av ~= bv then return av > bv end
    end
    return false
end

local function readSmallFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local value = f:read("*a")
    f:close()
    return value and value:match("^%s*(.-)%s*$") or nil
end

local function crc32File(path)
    local bit = bit or bit32
    if not bit then return nil, "bit library unavailable" end

    local file = io.open(path, "rb")
    if not file then return nil, "file cannot be opened" end
    local crc = 0xFFFFFFFF
    local bytes = 0
    local lookup = {}
    for i = 0, 255 do
        local value = i
        for _ = 1, 8 do
            if bit.band(value, 1) ~= 0 then
                value = bit.bxor(bit.rshift(value, 1), 0xEDB88320)
            else
                value = bit.rshift(value, 1)
            end
        end
        lookup[i] = value
    end

    while true do
        local chunk = file:read(8192)
        if not chunk then break end
        bytes = bytes + #chunk
        for i = 1, #chunk do
            local index = bit.band(bit.bxor(crc, chunk:byte(i)), 0xFF)
            crc = bit.bxor(bit.rshift(crc, 8), lookup[index])
        end
    end
    file:close()
    local finalCrc = bit.bnot(crc)
    if finalCrc < 0 then finalCrc = finalCrc + 4294967296 end
    return string.format("%08x", finalCrc), bytes
end

local function validateUpdateFile(path, expectedVersion, expectedChecksum)
    local checksum, sizeOrError = crc32File(path)
    if not checksum then return false, sizeOrError end
    local size = sizeOrError
    if size < UPDATE_MIN_SIZE or size > UPDATE_MAX_SIZE then
        return false, "unexpected file size: " .. tostring(size)
    end
    if checksum:lower() ~= tostring(expectedChecksum):lower() then
        return false, "checksum mismatch"
    end

    local file = io.open(path, "r")
    if not file then return false, "file cannot be opened" end
    local firstLine = file:read("*l") or ""
    local secondLine = file:read("*l") or ""
    file:close()

    if not firstLine:match('^%s*script_name%s*%(%s*"AutoGUN"%s*%)') then
        return false, "invalid script header"
    end
    local embeddedVersion = secondLine:match('script_version%s*%(%s*"([%d%.]+)"%s*%)')
    if not embeddedVersion or embeddedVersion ~= expectedVersion then
        return false, "version inside script does not match manifest"
    end
    return true
end

local info, err, ok
local downloadStatus = require("moonloader").download_status

-- downloadUrlToFile emits BINDSTATUS notifications (1..60), not HTTP status codes.
-- STATUS_ENDDOWNLOADDATA means the file data is ready, but some downloads finish
-- with STATUSEX_ENDDOWNLOAD only (small files, cached responses, some MoonLoader
-- builds never emit the data-complete status), so the final notification decides
-- by the file that actually arrived: content present -> success, otherwise failure.
--
-- The next step of the update chain must NOT start from inside the current
-- download's callback: MoonLoader still holds the download session there and a
-- nested downloadUrlToFile fails with "device or resource busy", which used to
-- kill the whole script. Continue the chain from a fresh thread after a short
-- delay, the same pattern other MoonLoader updaters use between downloads, and
-- never let a download error propagate out of this file.
-- Raw GitHub responses are cached by its CDN and by the local WinInet cache
-- (max-age=300), so a just-published release can look unavailable for up to
-- five minutes ("installed vX is the latest" right after a push). A unique
-- query string on every request forces all caches to fetch the truth from
-- origin - the same trick other MoonLoader updaters use.
local function uncachedUrl(url)
    return url .. (url:find("?", 1, true) and "&" or "?")
        .. "ag=" .. tostring(os.time()) .. "." .. tostring(math.random(100000, 999999))
end

local function downloadFile(url, path, onComplete, onError)
    local finished = false
    local function fileHasContent()
        local file = io.open(path, "rb")
        if not file then return false end
        local size = file:seek("end")
        file:close()
        return (tonumber(size) or 0) > 0
    end
    local function finish(success)
        if finished then return end
        finished = true
        if success then
            lua_thread.create(function()
                wait(250)
                local okRun, runError = pcall(onComplete)
                if not okRun then
                    print("[AutoGUN] update step failed: " .. tostring(runError))
                    err("Шаг обновления не выполнен, подробности в moonloader.log")
                end
            end)
        else
            os.remove(path)
            onError()
        end
    end
    local started = pcall(downloadUrlToFile, url, path, function(_, status)
        if status == downloadStatus.STATUS_ENDDOWNLOADDATA then
            finish(true)
        elseif status == downloadStatus.STATUSEX_ENDDOWNLOAD then
            finish(fileHasContent())
        end
    end)
    if not started then
        finish(false)
    end
end

local function checkForUpdate(manual)
    manual = manual == true
    if type(downloadUrlToFile) ~= "function" then
        if manual then err("Функция загрузки недоступна в этой версии MoonLoader") end
        return
    end
    if type(downloadStatus) ~= "table"
        or not downloadStatus.STATUS_ENDDOWNLOADDATA
        or not downloadStatus.STATUSEX_ENDDOWNLOAD then
        if manual then err("В этой версии MoonLoader недоступны статусы загрузки") end
        return
    end
    if manual then info("Проверяю наличие обновлений...") end

    local versionPath = getGameDirectory() .. "\\moonloader\\autogun-version.tmp"
    local checksumPath = getGameDirectory() .. "\\moonloader\\" .. UPDATE_CHECKSUM_TMP

    downloadFile(uncachedUrl(UPDATE_VERSION_URL), versionPath, function()
        local remoteVersion = readSmallFile(versionPath)
        os.remove(versionPath)
        if not remoteVersion or not remoteVersion:match("^%d+%.?[%d%.]*$") then
            print("[AutoGUN] update check: server returned an invalid version payload")
            if manual then err("Не удалось получить корректную версию с сервера") end
            return
        end

        local currentVersion = VERSION
        if not versionIsNewer(remoteVersion, currentVersion) then
            -- Log what the server actually returned: if it differs from the
            -- installed version, the check hit stale content (CDN/origin
            -- propagation) and the report is diagnosable from one line.
            print("[AutoGUN] update check: installed v" .. currentVersion .. " is the latest (server reported v" .. remoteVersion .. ")")
            if manual then ok("Установлена последняя версия: v" .. currentVersion) end
            return
        end
        print("[AutoGUN] update check: v" .. remoteVersion .. " available, updating from v" .. currentVersion)

        -- info() instead of a raw sampAddChatMessage: toGameEncoding is declared
        -- further down the file and is not visible here (it would resolve to a
        -- nil global and abort the update), while info() already applies the
        -- encoding conversion, the [AutoGUN] prefix and message chunking.
        info("Доступно обновление: v" .. remoteVersion)
        info("Текущая версия: v" .. currentVersion)

        downloadFile(uncachedUrl(UPDATE_CHECKSUM_URL), checksumPath, function()
            local manifest = readSmallFile(checksumPath)
            os.remove(checksumPath)
            local manifestVersion, expectedChecksum = manifest and manifest:match("^(%d+%.?[%d%.]*)|([%x]+)$")
            if manifestVersion ~= remoteVersion or not expectedChecksum or #expectedChecksum ~= 8 then
                if manual then err("Манифест обновления повреждён или не соответствует версии") end
                sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} Invalid update verification manifest; current version kept.", -1)
                return
            end

            local scriptPath = thisScript().path
            local tempPath = scriptPath .. UPDATE_TMP_SUFFIX
            downloadFile(uncachedUrl(UPDATE_SCRIPT_URL), tempPath, function()
                local valid, validationError = validateUpdateFile(tempPath, remoteVersion, expectedChecksum)
                if not valid then
                    os.remove(tempPath)
                    if manual then err("Проверка обновления не пройдена: " .. tostring(validationError)) end
                    sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} Update rejected: " .. tostring(validationError) .. ".", -1)
                    return
                end

                local backupPath = scriptPath .. ".autogun-backup"
                os.remove(backupPath)
                if not os.rename(scriptPath, backupPath) then
                    os.remove(tempPath)
                    if manual then err("Не удалось создать резервную копию скрипта") end
                    sampAddChatMessage("{FBBF24}[AutoGUN]{F8FAFC} Update verified, but backup creation failed; current version kept.", -1)
                    return
                end

                if not os.rename(tempPath, scriptPath) then
                    local restored = os.rename(backupPath, scriptPath)
                    os.remove(tempPath)
                    if restored then
                        if manual then err("Установка не удалась. Предыдущая версия восстановлена") end
                        sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} Install failed; previous version restored.", -1)
                    else
                        sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} CRITICAL: install and rollback failed. Backup: " .. backupPath, -1)
                    end
                    return
                end

                -- Keep the backup until MoonLoader reloads successfully; do not delete it here.
                print("[AutoGUN] update v" .. remoteVersion .. " installed; reload the script or restart the game")
                if manual then ok("Обновление v" .. remoteVersion .. " установлено. Перезагрузи скрипт или игру.")
                else sampAddChatMessage("{34D399}[AutoGUN]{F8FAFC} Update v" .. remoteVersion .. " verified and installed. Reload the script or restart the game.", -1) end
            end, function()
                if manual then err("Не удалось скачать файл обновления: MoonLoader завершил загрузку с ошибкой") end
                sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} Update download failed; current version kept.", -1)
            end)
        end, function()
            os.remove(checksumPath)
            if manual then err("Не удалось загрузить манифест проверки: MoonLoader завершил загрузку с ошибкой") end
            sampAddChatMessage("{FB7185}[AutoGUN]{F8FAFC} Update verification manifest unavailable; current version kept.", -1)
        end)
    end, function()
        os.remove(versionPath)
        print("[AutoGUN] update check: version download failed")
        if manual then err("Не удалось проверить обновления: MoonLoader завершил загрузку с ошибкой") end
    end)
end

-- GUI для управления биндами (основная работа скрипта не зависит от mimgui).
local imguiAvailable, imgui = pcall(require, "mimgui")
local ffiAvailable, ffi = pcall(require, "ffi")
local encodingAvailable, encoding = pcall(require, "encoding")
if encodingAvailable then
    encoding.default = "CP1251"
end

-- mimgui ожидает UTF-8, тогда как строки этого скрипта хранятся в CP1251.
local function guiText(value)
    local textValue = tostring(value or "")
    if encodingAvailable and encoding.UTF8 then
        return encoding.UTF8(textValue)
    end
    return textValue
end

local guiAvailable = imguiAvailable and ffiAvailable and encodingAvailable

-- =========================================================
--  НАСТРОЙКА
-- =========================================================
local SETTINGS = {
    openCommand = "/gun",
    timeout = 8,
    maxAmmo = 9999,
    defaultAmmo = 50,
}

local INI_PATH = "AutoGUN.ini"

-- =========================================================
--  ОФОРМЛЕНИЕ ЧАТА
-- =========================================================
local UI = {
    prefix = "{38BDF8}[AutoGUN]{64748B}> ",
    accent = "{38BDF8}",
    muted = "{94A3B8}",
    white = "{F8FAFC}",
    tag = {
        ok = "{34D399}[+]{F8FAFC} ",
        err = "{FB7185}[x]{F8FAFC} ",
        warn = "{FBBF24}[!]{F8FAFC} ",
        info = "{60A5FA}[i]{F8FAFC} ",
    },
}

-- SA-MP chat line safety. Messages up to the client limit stay on one line.
-- Longer messages are split into balanced chunks; color tags are never split.
local CHAT_MESSAGE_LIMIT = 140
local CHAT_CONTINUATION_PREFIX = UI.prefix .. UI.muted .. "  | "

-- Source files are UTF-8, while SA-MP chat and MoonLoader console expect CP1251.
local function toGameEncoding(value)
    local textValue = tostring(value or "")
    if encodingAvailable and encoding and type(encoding.CP1251) == "function" then
        local success, converted = pcall(encoding.CP1251, textValue)
        if success and converted then return converted end
    end
    return textValue
end

local function addChatMessageSafe(message, color)
    message = toGameEncoding(message)
    color = color or -1

    if #message <= CHAT_MESSAGE_LIMIT then
        sampAddChatMessage(message, color)
        return
    end

    -- Reserve room for the continuation prefix and the active color tag.
    -- Use the same payload size for the first chunk to avoid tiny orphan lines
    -- when a message exceeds the limit by only a few bytes.
    local payloadLimit = CHAT_MESSAGE_LIMIT - #CHAT_CONTINUATION_PREFIX - 8
    if payloadLimit < 16 then payloadLimit = CHAT_MESSAGE_LIMIT end

    local current = ""
    local activeColor = ""
    local position = 1
    local firstChunk = true

    while position <= #message do
        local rest = message:sub(position)
        local token = rest:match("^{%x%x%x%x%x%x}") or message:sub(position, position)
        local limit = payloadLimit

        if not firstChunk then
            limit = CHAT_MESSAGE_LIMIT
        end

        if #current + #token > limit then
            if current ~= "" then
                sampAddChatMessage(current, color)
            end
            current = CHAT_CONTINUATION_PREFIX .. activeColor
            firstChunk = false
        end

        current = current .. token
        if token:match("^{%x%x%x%x%x%x}$") then
            activeColor = token
        end
        position = position + #token
    end

    if current ~= "" then
        sampAddChatMessage(current, color)
    end
end

local function chat(kind, text)
    addChatMessageSafe(UI.prefix .. (UI.tag[kind] or "") .. tostring(text or ""), -1)
end

local function line(text)
    addChatMessageSafe(UI.prefix .. UI.muted .. "  | " .. tostring(text or ""), -1)
end

ok = function(text) chat("ok", text) end
err = function(text) chat("err", text) end
local function warn(text) chat("warn", text) end
info = function(text) chat("info", text) end

-- =========================================================
--  ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ
-- =========================================================
local function trim(value)
    return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Строчные буквы для английского и русского текста в CP1251.
local function lower(value)
    local text = tostring(value or "")
    text = text:gsub("[A-Z]", function(char) return string.char(char:byte() + 32) end)
    text = text:gsub("[\192-\223]", function(char) return string.char(char:byte() + 32) end)
    return text:gsub("\168", "\184")
end

local function stripColors(value)
    return (tostring(value or ""):gsub("{%x%x%x%x%x%x}", ""))
end

local function normalize(value)
    local text = lower(stripColors(value))
    text = text:gsub("\184", "\229")
    text = text:gsub("%s+", " ")
    return trim(text)
end

-- getGameTimer() is the game clock in milliseconds. The modulo calculation
-- keeps elapsed-time checks valid when the 32-bit timer wraps around.
local TIMER_MODULO = 4294967296
local function nowMs()
    if type(getGameTimer) == "function" then
        local called, value = pcall(getGameTimer)
        value = called and tonumber(value) or nil
        if value then return value % TIMER_MODULO end
    end
    -- Fallback for non-standard MoonLoader builds without getGameTimer().
    return math.floor(os.clock() * 1000) % TIMER_MODULO
end

local function elapsedMs(startedAt)
    local difference = nowMs() - (tonumber(startedAt) or 0)
    if difference < 0 then difference = difference + TIMER_MODULO end
    return difference
end

local function validCommand(command)
    return type(command) == "string"
        and command:match("^[a-zA-Z0-9_]+$") ~= nil
        and #command >= 1
        and #command <= 32
end

-- =========================================================
--  КЛАВИШИ
--  Поддерживаются: 0-9, A-Z, F1-F12, NUMPAD0-NUMPAD9
-- =========================================================
-- Возвращает (имя в верхнем регистре, VK-код) или nil.
local function parseKey(raw)
    local name = trim(raw):upper():gsub("^VK_", "")
    if name == "" then return nil end

    if #name == 1 then
        local byte = name:byte()
        if (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) then
            return name, byte
        end
        return nil
    end

    local fn = name:match("^F(%d+)$")
    if fn then
        fn = tonumber(fn)
        if fn >= 1 and fn <= 12 then return name, 0x6F + fn end
        return nil
    end

    local pad = name:match("^NUMPAD(%d)$")
    if pad then return name, 0x60 + tonumber(pad) end

    return nil
end

-- =========================================================
--  ОРУЖИЕ, БИНДЫ И INI
-- =========================================================
local weapons = {}
local binds = {} -- { key = "2", vk = 50, command = "de", ammo = 50 }

local function findWeapon(command)
    command = lower(trim(command))
    for index, weapon in ipairs(weapons) do
        if weapon.command == command then return index, weapon end
    end
end

local function findBind(keyName)
    for index, bind in ipairs(binds) do
        if bind.key == keyName then return index, bind end
    end
end

local function sortWeapons()
    table.sort(weapons, function(left, right)
        return left.command < right.command
    end)
end

local function sortBinds()
    table.sort(binds, function(left, right)
        return left.key < right.key
    end)
end

local function saveWeapons()
    local data = {
        weapons = {},
        weapon_ammo = {},
        binds = {},
        settings = {
            open_command = SETTINGS.openCommand,
            timeout = SETTINGS.timeout,
            max_ammo = SETTINGS.maxAmmo,
            default_ammo = SETTINGS.defaultAmmo,
        },
    }
    for _, weapon in ipairs(weapons) do
        data.weapons[weapon.command] = weapon.name
        data.weapon_ammo[weapon.command] = tostring(weapon.defaultAmmo or SETTINGS.defaultAmmo)
    end
    -- Ключ с префиксом, чтобы INI не превращал "2" в число.
    for _, bind in ipairs(binds) do
        data.binds["key_" .. bind.key] = bind.command .. " " .. bind.ammo
    end

    local called, result = pcall(inicfg.save, data, INI_PATH)
    if not called or result == false then
        print(toGameEncoding("[AutoGUN] Ошибка сохранения INI: " .. tostring(result)))
        err("Не удалось сохранить AutoGUN.ini")
        return false
    end
    return true
end

local function loadWeapons()
    weapons = {}
    binds = {}

    local existed = doesFileExist(INI_PATH)
    local defaults = {
        weapons = {},
        weapon_ammo = {},
        binds = {},
        settings = {
            open_command = SETTINGS.openCommand,
            timeout = SETTINGS.timeout,
            max_ammo = SETTINGS.maxAmmo,
            default_ammo = SETTINGS.defaultAmmo,
        },
    }
    local called, data = pcall(inicfg.load, defaults, INI_PATH)
    if not called or type(data) ~= "table" then
        print(toGameEncoding("[AutoGUN] Ошибка чтения INI: " .. tostring(data)))
        warn("AutoGUN.ini не прочитан - создан пустой список")
        saveWeapons()
        return
    end

    -- Настройки загружаются до биндов, чтобы корректно проверить их лимиты.
    local storedSettings = type(data.settings) == "table" and data.settings or {}
    local openCommand = trim(storedSettings.open_command or SETTINGS.openCommand)
    if openCommand:sub(1, 1) ~= "/" then openCommand = "/" .. openCommand end
    if validCommand(openCommand:sub(2)) then
        SETTINGS.openCommand = openCommand
    end

    local timeout = tonumber(storedSettings.timeout)
    if timeout and timeout >= 1 and timeout <= 60 then
        SETTINGS.timeout = math.floor(timeout)
    end

    local maxAmmo = tonumber(storedSettings.max_ammo)
    if maxAmmo and maxAmmo >= 1 and maxAmmo <= 100000 then
        SETTINGS.maxAmmo = math.floor(maxAmmo)
    end

    local defaultAmmo = tonumber(storedSettings.default_ammo)
    if defaultAmmo and defaultAmmo >= 1 and defaultAmmo <= SETTINGS.maxAmmo then
        SETTINGS.defaultAmmo = math.floor(defaultAmmo)
    end
    if SETTINGS.defaultAmmo > SETTINGS.maxAmmo then
        SETTINGS.defaultAmmo = math.min(50, SETTINGS.maxAmmo)
    end

    local used = {}
    local section = type(data.weapons) == "table" and data.weapons or {}
    local ammoSection = type(data.weapon_ammo) == "table" and data.weapon_ammo or {}
    for command, name in pairs(section) do
        local cmd = lower(trim(command))
        local title = trim(name)
        local weaponAmmo = tonumber(ammoSection[cmd]) or SETTINGS.defaultAmmo
        if weaponAmmo < 1 or weaponAmmo > SETTINGS.maxAmmo then
            weaponAmmo = SETTINGS.defaultAmmo
        end
        if validCommand(cmd) and title ~= "" and not used[cmd] then
            used[cmd] = true
            weapons[#weapons + 1] = {
                command = cmd,
                name = title,
                defaultAmmo = math.floor(weaponAmmo),
            }
        end
    end
    sortWeapons()

    local usedKeys = {}
    local bindSection = type(data.binds) == "table" and data.binds or {}
    for rawKey, value in pairs(bindSection) do
        local keyPart = tostring(rawKey):match("^key_(.+)$")
        local keyName, vk = parseKey(keyPart)
        local cmd, ammo = tostring(value):match("^(%S+)%s+(%d+)$")
        ammo = tonumber(ammo)
        if keyName and cmd and ammo and ammo >= 1 and ammo <= SETTINGS.maxAmmo
            and not usedKeys[keyName] then
            usedKeys[keyName] = true
            binds[#binds + 1] = { key = keyName, vk = vk, command = lower(cmd), ammo = ammo }
        end
    end
    sortBinds()

    if not existed then saveWeapons() end
end

-- =========================================================
--  ВЫДАЧА ОРУЖИЯ
-- =========================================================
local state = {
    active = false,
    step = "idle",
    name = "",
    ammo = 0,
    started = 0,
    stepStarted = 0,
    openPending = false,
}

local scanState = {
    active = false,
    openPending = false,
    started = 0,
    items = {},
    errorText = "",
}

-- Одноразовая метка: меняем серверное сообщение только после ответа,
-- отправленного самим AutoGUN. Обычные сообщения сервера не затрагиваются.
local serverResponseQueue = {}
local SERVER_RESPONSE_TIMEOUT = 12

local function markScriptPurchase(name, ammo)
    serverResponseQueue[#serverResponseQueue + 1] = {
        name = tostring(name or ""),
        ammo = tonumber(ammo) or 0,
        startedAt = nowMs(),
    }
end

local function purgeExpiredResponses()
    while #serverResponseQueue > 0 do
        if elapsedMs(serverResponseQueue[1].startedAt) > SERVER_RESPONSE_TIMEOUT * 1000 then
            table.remove(serverResponseQueue, 1)
        else
            break
        end
    end
end

-- На сервере подтверждение приходит отдельной короткой фразой:
-- "Успешное использование!". Названия оружия в ней нет, поэтому
-- проверяем именно эту фразу, но только пока ожидается ответ на запрос AutoGUN.
local function isPurchaseSuccessMessage(message)
    local clean = normalize(message)
    local expected = normalize("Успешное использование")
    return clean:find(expected, 1, true) ~= nil
end

-- Сервер сообщает об остатке отдельной строкой, например:
-- "У вас в наличии только 17 шт". Подменяем её только пока ждём ответ
-- на собственный запрос AutoGUN.
local function isInsufficientStockMessage(message)
    local clean = normalize(message)
    return clean:find(normalize("у вас в наличии только"), 1, true) ~= nil
        or clean:find(normalize("в наличии только"), 1, true) ~= nil
end

local function getInsufficientStockAmount(message)
    local clean = normalize(message)
    local amount = clean:match("в наличии только%s+(%d+)")
        or clean:match("у вас только%s+(%d+)")
    return tonumber(amount)
end

function sampev.onServerMessage(color, message)
    purgeExpiredResponses()
    local pending = serverResponseQueue[1]
    if not pending then return end

    if isInsufficientStockMessage(message) then
        table.remove(serverResponseQueue, 1)
        local available = getInsufficientStockAmount(message)
        if available then
            -- Keep the message short: SA-MP chat has a strict line-length limit.
            err("Мало в наличии: " .. available .. "/" .. pending.ammo .. " шт.")
        else
            err("Недостаточно в наличии для выдачи: " .. UI.white .. pending.name)
        end
        return false
    end

    if isPurchaseSuccessMessage(message) then
        table.remove(serverResponseQueue, 1)
        local custom = UI.prefix .. UI.tag.ok
            .. "Успешно выдано: " .. UI.white .. pending.name
            .. UI.muted .. " - " .. UI.white .. pending.ammo .. " патр."
        addChatMessageSafe(custom, -1)
        return false
    end
end

local function resetState()
    state.active = false
    state.step = "idle"
    state.name = ""
    state.ammo = 0
    state.started = 0
    state.stepStarted = 0
    state.openPending = false
end

local function beginPurchase(weapon, argument)
    if scanState.active then
        warn("Сначала заверши сканирование /gun")
        return false
    end
    if state.active then
        warn("Подожди: предыдущая выдача ещё не завершилась")
        return false
    end

    local rawAmmo = trim(argument)
    local ammo = rawAmmo == "" and (tonumber(weapon.defaultAmmo) or SETTINGS.defaultAmmo) or tonumber(rawAmmo)
    if not ammo or ammo < 1 then
        info("Использование: " .. UI.accent .. "/" .. weapon.command .. UI.muted .. " [патроны]")
        return false
    end

    ammo = math.floor(ammo)
    if ammo > SETTINGS.maxAmmo then
        err("Максимум патронов за раз: " .. SETTINGS.maxAmmo)
        return false
    end

    state.active = true
    state.step = "list"
    state.name = weapon.name
    state.ammo = ammo
    state.started = nowMs()
    state.stepStarted = state.started
    state.openPending = true
    return true
end

local function findRow(style, text, weaponName, requestedAmmo)
    local wanted = normalize(weaponName)
    local exactRows, prefixRows, partialRows = {}, {}, {}
    local row = 0
    local first = true
    requestedAmmo = tonumber(requestedAmmo) or 0

    for sourceLine in tostring(text or ""):gmatch("[^\r\n]+") do
        -- In tab-list dialogs the first line contains column headers, not an item.
        if not (style == 5 and first) then
            local clean = normalize(sourceLine)
            local firstColumn = normalize(sourceLine:match("^([^\t]+)") or sourceLine)
            local matchType

            if clean == wanted or firstColumn == wanted then
                matchType = exactRows
            elseif clean:sub(1, #wanted) == wanted or firstColumn:sub(1, #wanted) == wanted then
                matchType = prefixRows
            elseif clean:find(wanted, 1, true) or firstColumn:find(wanted, 1, true) then
                matchType = partialRows
            end

            if matchType then
                -- Examples supported: "Desert Eagle (206 пт.)", "Desert Eagle (300 патронов)".
                local ammo = tonumber(
                    clean:match("%((%d+)%s*пт")
                    or clean:match("%((%d+)%s*патрон")
                    or clean:match("(%d+)%s*пт")
                    or clean:match("(%d+)%s*патрон")
                )
                matchType[#matchType + 1] = { row = row, ammo = ammo }
            end
            row = row + 1
        end
        first = false
    end

    -- Prefer exact names, then prefix, then partial matches.
    local candidates = #exactRows > 0 and exactRows
        or (#prefixRows > 0 and prefixRows or partialRows)

    if #candidates == 0 then return nil, "not_found" end

    -- Duplicate names are valid: choose the first entry with enough ammunition.
    for _, candidate in ipairs(candidates) do
        if candidate.ammo and candidate.ammo >= requestedAmmo then
            return candidate.row, "matched"
        end
    end

    -- If the dialog does not expose ammo counts, preserve compatibility and
    -- select the first matching row. If all counts are known and too low, fail clearly.
    local hasUnknownAmmo = false
    for _, candidate in ipairs(candidates) do
        if candidate.ammo == nil then
            hasUnknownAmmo = true
            break
        end
    end
    if hasUnknownAmmo then return candidates[1].row, "matched_unverified" end

    return nil, "insufficient"
end

local function isListDialog(style)
    return style == 2 or style == 4 or style == 5
end

local function parseGunDialogRows(style, text)
    local items = {}
    local first = true
    local ignored = {
        [normalize("Назад")] = true,
        [normalize("Выход")] = true,
        [normalize("Закрыть")] = true,
        [normalize("Отмена")] = true,
        [normalize("Back")] = true,
        [normalize("Close")] = true,
        [normalize("Cancel")] = true,
    }

    for sourceLine in tostring(text or ""):gmatch("[^\r\n]+") do
        if not (style == 5 and first) then
            local cleanLine = trim(stripColors(sourceLine))
            local name = trim(cleanLine:match("^([^\t]+)") or cleanLine)
            local normalizedName = normalize(name)
            if name ~= "" and not ignored[normalizedName] and #name <= 120 then
                items[#items + 1] = {
                    name = name,
                    display = trim(cleanLine:gsub("\t+", "  |  ")),
                }
            end
        end
        first = false
    end
    return items
end

local function startGunScan()
    if state.active then
        warn("Сначала заверши текущую выдачу")
        return
    end
    if scanState.active then
        warn("Сканирование /gun уже выполняется")
        return
    end
    scanState.items = {}
    scanState.errorText = ""
    scanState.active = true
    scanState.openPending = true
    scanState.started = nowMs()
    info("Сканирование списка оружия запущено...")
end

function sampev.onSendCommand(commandText)
    local rawCommand, argument = tostring(commandText or ""):match("^/(%S+)%s*(.*)$")
    if not rawCommand then return end

    local _, weapon = findWeapon(rawCommand)
    if not weapon then return end

    beginPurchase(weapon, argument)
    return false
end

function sampev.onShowDialog(id, style, title, button1, button2, text)
    -- Scanner handles only the list dialog opened by its own /gun request.
    if scanState.active then
        if isListDialog(style) then
            local items = parseGunDialogRows(style, text)
            if #items > 0 then
                scanState.items = items
                scanState.active = false
                scanState.openPending = false
                scanState.errorText = "Найдено позиций: " .. tostring(#items)
                sampSendDialogResponse(id, 0, -1, "")
                ok("Сканирование завершено: " .. #items .. " поз.")
                return false
            end
        end
        return
    end

    if not state.active then return end

    if state.step == "list" then
        if not isListDialog(style) then return end

        local row, matchState = findRow(style, text, state.name, state.ammo)
        if row == nil then
            if matchState == "insufficient" then
                err("Нет записи " .. UI.white .. state.name .. UI.muted
                    .. " с достаточным количеством патронов (" .. state.ammo .. " шт.)")
                resetState()
                return false
            end
            -- A genuinely unrelated dialog is not consumed; the normal timeout handles it.
            return
        end

        state.step = "amount"
        state.stepStarted = nowMs()
        sampSendDialogResponse(id, 1, row, "")
        return false
    end

    if state.step == "amount" and style == 1 then
        -- The input dialog is accepted only immediately after the matched gun
        -- row was selected. This prevents a stale transaction from swallowing
        -- an unrelated input window much later.
        if elapsedMs(state.stepStarted) > 4000 then return end
        local name, ammo = state.name, state.ammo
        markScriptPurchase(name, ammo)
        sampSendDialogResponse(id, 1, 0, tostring(ammo))
        resetState()
        info("Запрос отправлен: " .. UI.white .. name .. UI.muted .. " - " .. UI.white .. ammo .. " патр.")
        return false
    end
end

-- =========================================================
--  КОМАНДЫ УПРАВЛЕНИЯ
-- =========================================================
local RESERVED = {
    gun = true,
    addgun = true,
    delgun = true,
    listguns = true,
    gunhelp = true,
    gunstop = true,
    bindgun = true,
    unbindgun = true,
    listbinds = true,
    bindgui = true,
    gunui = true,
    gunscan = true,
}

local function addGun(argument)
    argument = trim(argument)
    local rawCommand, name = argument:match("^(%S+)%s+(.+)$")
    if not rawCommand or not name then
        info("Использование: " .. UI.accent .. "/addgun " .. UI.muted .. "<команда> <название из /gun>")
        return
    end

    local command = lower(trim(rawCommand:gsub("^/", "")))
    name = trim(name)

    if not validCommand(command) then
        err("Команда: только латиница, цифры и _ (до 32 символов)")
        return
    end
    if RESERVED[command] then
        err("/" .. command .. " - служебная команда скрипта")
        return
    end
    if findWeapon(command) then
        err("/" .. command .. " уже добавлена")
        return
    end

    weapons[#weapons + 1] = { command = command, name = name, defaultAmmo = SETTINGS.defaultAmmo }
    sortWeapons()
    if not saveWeapons() then
        local index = findWeapon(command)
        if index then table.remove(weapons, index) end
        return
    end

    ok("Добавлено: " .. UI.accent .. "/" .. command .. UI.muted .. " - " .. UI.white .. name)
end

local function deleteGun(argument)
    local command = lower(trim(argument))
    local index, weapon = findWeapon(command)
    if not index then
        err("Оружие /" .. command .. " не найдено")
        return
    end

    table.remove(weapons, index)

    -- Вместе с оружием удаляем его бинды.
    local removedBinds = {}
    for i = #binds, 1, -1 do
        if binds[i].command == command then
            table.insert(removedBinds, 1, binds[i])
            table.remove(binds, i)
        end
    end

    if not saveWeapons() then
        table.insert(weapons, index, weapon)
        for _, bind in ipairs(removedBinds) do binds[#binds + 1] = bind end
        sortBinds()
        return
    end
    ok("Удалено: " .. UI.white .. weapon.name)
    if #removedBinds > 0 then
        info("Также удалено биндов: " .. #removedBinds)
    end
end

local function listGuns()
    if #weapons == 0 then
        warn("Список пуст " .. UI.muted .. "| " .. UI.accent .. "/addgun de Desert Eagle")
        return
    end

    info(UI.white .. "Оружие" .. UI.muted .. " | " .. UI.white .. #weapons .. " шт.")
    for index, weapon in ipairs(weapons) do
        line(UI.muted .. index .. ". " .. UI.accent .. "/" .. weapon.command
            .. UI.muted .. " - " .. UI.white .. weapon.name
            .. UI.muted .. " (по умолчанию: " .. tostring(weapon.defaultAmmo or SETTINGS.defaultAmmo) .. ")")
    end
end

-- /bindgun <клавиша> <команда> <патроны>
local function bindGun(argument)
    local rawKey, rawCommand, rawAmmo = trim(argument):match("^(%S+)%s+(%S+)%s+(%d+)$")
    if not rawKey then
        info("Использование: " .. UI.accent .. "/bindgun " .. UI.muted .. "<клавиша> <команда> <патроны>")
        line(UI.muted .. "Пример: " .. UI.accent .. "/bindgun 2 de 50")
        line(UI.muted .. "Клавиши: 0-9, A-Z, F1-F12, NUMPAD0-NUMPAD9")
        return
    end

    local keyName, vk = parseKey(rawKey)
    if not keyName then
        err("Неизвестная клавиша. Доступно: 0-9, A-Z, F1-F12, NUMPAD0-NUMPAD9")
        return
    end

    local command = lower(trim(rawCommand:gsub("^/", "")))
    if not findWeapon(command) then
        err("Оружие /" .. command .. " не найдено. Сначала добавь его через /addgun")
        return
    end

    local ammo = math.floor(tonumber(rawAmmo))
    if ammo < 1 or ammo > SETTINGS.maxAmmo then
        err("Патроны: от 1 до " .. SETTINGS.maxAmmo)
        return
    end

    local oldIndex, oldBind = findBind(keyName)
    if oldIndex then
        binds[oldIndex] = { key = keyName, vk = vk, command = command, ammo = ammo }
    else
        binds[#binds + 1] = { key = keyName, vk = vk, command = command, ammo = ammo }
    end
    sortBinds()

    if not saveWeapons() then
        -- откат
        local newIndex = findBind(keyName)
        if newIndex then table.remove(binds, newIndex) end
        if oldBind then binds[#binds + 1] = oldBind end
        sortBinds()
        return
    end

    ok("Бинд: " .. UI.accent .. "[" .. keyName .. "]" .. UI.muted .. " - "
        .. UI.white .. "/" .. command .. " " .. ammo .. " патр."
        .. (oldBind and (UI.muted .. " (заменён)") or ""))
end

local function unbindGun(argument)
    local keyName = parseKey(argument)
    if not keyName then
        info("Использование: " .. UI.accent .. "/unbindgun " .. UI.muted .. "<клавиша>")
        return
    end

    local index, bind = findBind(keyName)
    if not index then
        err("На клавише " .. keyName .. " нет бинда")
        return
    end

    table.remove(binds, index)
    if not saveWeapons() then
        table.insert(binds, index, bind)
        return
    end
    ok("Бинд [" .. keyName .. "] удалён")
end

local function listBinds()
    if #binds == 0 then
        warn("Биндов нет " .. UI.muted .. "| " .. UI.accent .. "/bindgun 2 de 50")
        return
    end

    info(UI.white .. "Бинды" .. UI.muted .. " | " .. UI.white .. #binds .. " шт.")
    for index, bind in ipairs(binds) do
        line(UI.muted .. index .. ". " .. UI.accent .. "[" .. bind.key .. "]"
            .. UI.muted .. " - " .. UI.white .. "/" .. bind.command .. " " .. bind.ammo)
    end
end

local function help()
    info(UI.white .. "AutoGUN" .. UI.muted .. " | основные команды")
    line(UI.accent .. "/<оружие> [патроны]" .. UI.muted .. " - получить оружие (без числа: по умолчанию)")
    line(UI.accent .. "/addgun <cmd> <название>" .. UI.muted .. " - добавить оружие")
    line(UI.accent .. "/delgun <cmd>" .. UI.muted .. " - удалить оружие")
    line(UI.accent .. "/listguns" .. UI.muted .. " - показать список")
    line(UI.accent .. "/bindgun <клавиша> <cmd> <патроны>" .. UI.muted .. " - бинд на оружие")
    line(UI.accent .. "/unbindgun <клавиша>" .. UI.muted .. " - удалить бинд")
    line(UI.accent .. "/listbinds" .. UI.muted .. " - показать бинды")
    line(UI.accent .. "/gunui" .. UI.muted .. " - открыть панель AutoGUN")
    line(UI.accent .. "/gunscan" .. UI.muted .. " - сканировать список оружия из /gun")
    line(UI.accent .. "/gunupdate" .. UI.muted .. " - вручную проверить обновления")
    line(UI.accent .. "/bindgui" .. UI.muted .. " - открыть вкладку биндов (совместимость)")
    line(UI.accent .. "/gunstop" .. UI.muted .. " - отменить выдачу")
end

-- =========================================================
--  GUI УПРАВЛЕНИЯ БИНДАМИ (mimgui)
-- =========================================================
local bindGui = {
    open = nil,
    key = nil,
    command = nil,
    ammo = nil,
    capture = false,
    mode = "add",
    editingKey = nil,
    errorText = "",
    search = nil,
}

local panelGui = {
    tab = "overview",
}

local weaponGui = {
    command = nil,
    name = nil,
    defaultAmmo = nil,
    search = nil,
    mode = "add",
    editingCommand = nil,
    errorText = "",
}

local settingsGui = {
    openCommand = nil,
    timeout = nil,
    maxAmmo = nil,
    defaultAmmo = nil,
    errorText = "",
}

local function setGuiBuffer(buffer, value)
    if not guiAvailable or not buffer then return end
    local size = ffi.sizeof(buffer)
    ffi.fill(buffer, size, 0)
    local valueText = tostring(value or "")
    if #valueText > size - 1 then valueText = valueText:sub(1, size - 1) end
    if #valueText > 0 then ffi.copy(buffer, valueText, #valueText) end
end

local function getGuiBuffer(buffer)
    if not guiAvailable or not buffer then return "" end
    return ffi.string(buffer)
end

local function loadBindIntoGui(bind)
    if not guiAvailable or not bind then return end
    bindGui.mode = "edit"
    bindGui.editingKey = bind.key
    bindGui.errorText = ""
    setGuiBuffer(bindGui.key, bind.key)
    setGuiBuffer(bindGui.command, bind.command)
    bindGui.ammo[0] = bind.ammo
end

local function prepareNewBindGui()
    if not guiAvailable then return end
    bindGui.mode = "add"
    bindGui.editingKey = nil
    bindGui.capture = false
    bindGui.errorText = ""
    setGuiBuffer(bindGui.key, "")
    setGuiBuffer(bindGui.command, "")
    bindGui.ammo[0] = 50
end

local function copyBinds()
    local copy = {}
    for i, bind in ipairs(binds) do
        copy[i] = {
            key = bind.key,
            vk = bind.vk,
            command = bind.command,
            ammo = bind.ammo,
        }
    end
    return copy
end

local function copyWeapons()
    local copy = {}
    for i, weapon in ipairs(weapons) do
        copy[i] = {
            command = weapon.command,
            name = weapon.name,
            defaultAmmo = weapon.defaultAmmo or SETTINGS.defaultAmmo,
        }
    end
    return copy
end

local function setWeaponIntoGui(weapon)
    if not guiAvailable or not weapon then return end
    weaponGui.mode = "edit"
    weaponGui.editingCommand = weapon.command
    weaponGui.errorText = ""
    setGuiBuffer(weaponGui.command, weapon.command)
    setGuiBuffer(weaponGui.name, weapon.name)
    if weaponGui.defaultAmmo then weaponGui.defaultAmmo[0] = tonumber(weapon.defaultAmmo) or SETTINGS.defaultAmmo end
end

local function prepareNewWeaponGui()
    if not guiAvailable then return end
    weaponGui.mode = "add"
    weaponGui.editingCommand = nil
    weaponGui.errorText = ""
    setGuiBuffer(weaponGui.command, "")
    setGuiBuffer(weaponGui.name, "")
    if weaponGui.defaultAmmo then weaponGui.defaultAmmo[0] = SETTINGS.defaultAmmo end
end

local function saveWeaponFromGui()
    local command = lower(trim(getGuiBuffer(weaponGui.command)):gsub("^/", ""))
    local name = trim(getGuiBuffer(weaponGui.name))
    local defaultAmmo = weaponGui.defaultAmmo and tonumber(weaponGui.defaultAmmo[0]) or SETTINGS.defaultAmmo

    if not validCommand(command) then
        weaponGui.errorText = "Команда: латиница, цифры и _ (до 32 символов)."
        return
    end
    if RESERVED[command] then
        weaponGui.errorText = "Эта команда зарезервирована AutoGUN."
        return
    end
    if name == "" then
        weaponGui.errorText = "Укажи название оружия из списка /gun."
        return
    end
    if #name > 120 then
        weaponGui.errorText = "Название слишком длинное (максимум 120 байт)."
        return
    end
    if not defaultAmmo or defaultAmmo < 1 or defaultAmmo > SETTINGS.maxAmmo then
        weaponGui.errorText = "Патроны по умолчанию: от 1 до " .. SETTINGS.maxAmmo .. "."
        return
    end
    defaultAmmo = math.floor(defaultAmmo)

    local oldIndex
    local oldCommand = weaponGui.editingCommand
    if weaponGui.mode == "edit" and oldCommand then
        oldIndex = findWeapon(oldCommand)
        if not oldIndex then
            prepareNewWeaponGui()
            weaponGui.errorText = "Исходное оружие уже не найдено. Создай новое."
            return
        end
    end

    local conflictIndex = findWeapon(command)
    if conflictIndex and conflictIndex ~= oldIndex then
        weaponGui.errorText = "Команда /" .. command .. " уже занята."
        return
    end

    local weaponsBackup = copyWeapons()
    local bindsBackup = copyBinds()
    if oldIndex then
        weapons[oldIndex] = { command = command, name = name, defaultAmmo = defaultAmmo }
        if oldCommand ~= command then
            for _, bind in ipairs(binds) do
                if bind.command == oldCommand then bind.command = command end
            end
        end
    else
        weapons[#weapons + 1] = { command = command, name = name, defaultAmmo = defaultAmmo }
    end
    sortWeapons()
    sortBinds()

    if not saveWeapons() then
        weapons = weaponsBackup
        binds = bindsBackup
        weaponGui.errorText = "Не удалось сохранить INI. Изменения отменены."
        return
    end

    weaponGui.mode = "edit"
    weaponGui.editingCommand = command
    weaponGui.errorText = "Оружие сохранено."
    setGuiBuffer(weaponGui.command, command)
end

local function deleteWeaponFromGui()
    if not weaponGui.editingCommand then
        weaponGui.errorText = "Сначала выбери оружие из списка."
        return
    end

    local index = findWeapon(weaponGui.editingCommand)
    if not index then
        prepareNewWeaponGui()
        weaponGui.errorText = "Оружие уже удалено."
        return
    end

    local weaponsBackup = copyWeapons()
    local bindsBackup = copyBinds()
    local command = weapons[index].command
    table.remove(weapons, index)
    for i = #binds, 1, -1 do
        if binds[i].command == command then table.remove(binds, i) end
    end

    if not saveWeapons() then
        weapons = weaponsBackup
        binds = bindsBackup
        weaponGui.errorText = "Не удалось сохранить INI. Удаление отменено."
        return
    end

    prepareNewWeaponGui()
    weaponGui.errorText = "Оружие и связанные бинды удалены."
end

local function loadSettingsIntoGui()
    if not guiAvailable then return end
    setGuiBuffer(settingsGui.openCommand, SETTINGS.openCommand)
    settingsGui.timeout[0] = SETTINGS.timeout
    settingsGui.maxAmmo[0] = SETTINGS.maxAmmo
    settingsGui.defaultAmmo[0] = SETTINGS.defaultAmmo
    settingsGui.errorText = ""
end

local function saveSettingsFromGui()
    local openCommand = trim(getGuiBuffer(settingsGui.openCommand)):gsub("^/+", "")
    local timeout = tonumber(settingsGui.timeout[0])
    local maxAmmo = tonumber(settingsGui.maxAmmo[0])
    local defaultAmmo = tonumber(settingsGui.defaultAmmo[0])

    if not validCommand(openCommand) then
        settingsGui.errorText = "Команда открытия: только латиница, цифры и _."
        return
    end
    if not timeout or timeout < 1 or timeout > 60 then
        settingsGui.errorText = "Таймаут должен быть от 1 до 60 секунд."
        return
    end
    if not maxAmmo or maxAmmo < 1 or maxAmmo > 100000 then
        settingsGui.errorText = "Лимит патронов должен быть от 1 до 100000."
        return
    end
    if not defaultAmmo or defaultAmmo < 1 or defaultAmmo > maxAmmo then
        settingsGui.errorText = "Количество по умолчанию должно быть от 1 до нового лимита."
        return
    end

    timeout = math.floor(timeout)
    maxAmmo = math.floor(maxAmmo)
    defaultAmmo = math.floor(defaultAmmo)
    for _, bind in ipairs(binds) do
        if bind.ammo > maxAmmo then
            settingsGui.errorText = "Сначала измени бинд [" .. bind.key .. "]: в нём больше патронов, чем новый лимит."
            return
        end
    end
    for _, weapon in ipairs(weapons) do
        if (tonumber(weapon.defaultAmmo) or SETTINGS.defaultAmmo) > maxAmmo then
            settingsGui.errorText = "Сначала измени патроны по умолчанию у /" .. weapon.command .. "."
            return
        end
    end

    local previous = {
        openCommand = SETTINGS.openCommand,
        timeout = SETTINGS.timeout,
        maxAmmo = SETTINGS.maxAmmo,
        defaultAmmo = SETTINGS.defaultAmmo,
    }
    SETTINGS.openCommand = "/" .. openCommand
    SETTINGS.timeout = timeout
    SETTINGS.maxAmmo = maxAmmo
    SETTINGS.defaultAmmo = defaultAmmo

    if not saveWeapons() then
        SETTINGS.openCommand = previous.openCommand
        SETTINGS.timeout = previous.timeout
        SETTINGS.maxAmmo = previous.maxAmmo
        SETTINGS.defaultAmmo = previous.defaultAmmo
        loadSettingsIntoGui()
        settingsGui.errorText = "Не удалось сохранить INI. Настройки отменены."
        return
    end

    settingsGui.errorText = "Настройки сохранены."
    setGuiBuffer(settingsGui.openCommand, SETTINGS.openCommand)
end

local function saveBindFromGui()
    local keyName, vk = parseKey(trim(getGuiBuffer(bindGui.key)))
    local command = lower(trim(getGuiBuffer(bindGui.command)):gsub("^/", ""))
    local ammo = tonumber(bindGui.ammo[0])

    if not keyName then
        bindGui.errorText = "Укажи клавишу или используй захват клавиши."
        return
    end
    if not validCommand(command) or not findWeapon(command) then
        bindGui.errorText = "Сначала добавь оружие через /addgun."
        return
    end
    if not ammo or ammo < 1 or ammo > SETTINGS.maxAmmo then
        bindGui.errorText = "Количество патронов: от 1 до " .. SETTINGS.maxAmmo .. "."
        return
    end
    ammo = math.floor(ammo)

    local oldIndex, oldBind
    if bindGui.mode == "edit" and bindGui.editingKey then
        oldIndex, oldBind = findBind(bindGui.editingKey)
        if not oldIndex then
            prepareNewBindGui()
            bindGui.errorText = "Исходный бинд уже не найден. Создай новый."
            return
        end
    end

    local conflictIndex = findBind(keyName)
    if conflictIndex and conflictIndex ~= oldIndex then
        bindGui.errorText = "Клавиша " .. keyName .. " уже занята другим биндом."
        return
    end

    local backup = copyBinds()
    local newBind = { key = keyName, vk = vk, command = command, ammo = ammo }
    if oldIndex then
        binds[oldIndex] = newBind
    else
        binds[#binds + 1] = newBind
    end
    sortBinds()

    if not saveWeapons() then
        binds = backup
        bindGui.errorText = "Не удалось сохранить AutoGUN.ini. Изменения отменены."
        return
    end

    bindGui.mode = "edit"
    bindGui.editingKey = keyName
    bindGui.errorText = "Бинд сохранён."
    setGuiBuffer(bindGui.key, keyName)
end

local function deleteBindFromGui()
    if not bindGui.editingKey then
        bindGui.errorText = "Сначала выбери бинд из списка."
        return
    end

    local index = findBind(bindGui.editingKey)
    if not index then
        prepareNewBindGui()
        bindGui.errorText = "Бинд уже удалён."
        return
    end

    local backup = copyBinds()
    table.remove(binds, index)
    if not saveWeapons() then
        binds = backup
        bindGui.errorText = "Не удалось сохранить AutoGUN.ini. Удаление отменено."
        return
    end

    prepareNewBindGui()
    bindGui.errorText = "Бинд удалён."
end

local function openMainGui()
    if not guiAvailable then
        err("GUI недоступно: проверь mimgui, ffi и библиотеку encoding")
        return
    end
    panelGui.tab = "overview"
    prepareNewWeaponGui()
    if #binds > 0 then loadBindIntoGui(binds[1]) else prepareNewBindGui() end
    loadSettingsIntoGui()
    bindGui.open[0] = true
end

local function openBindGui()
    if not guiAvailable then
        err("GUI недоступно: проверь mimgui, ffi и библиотеку encoding")
        return
    end
    panelGui.tab = "binds"
    if #binds > 0 then loadBindIntoGui(binds[1]) else prepareNewBindGui() end
    bindGui.open[0] = true
end

local captureKeys = {}
for code = 48, 57 do captureKeys[#captureKeys + 1] = { name = string.char(code), vk = code } end
for code = 65, 90 do captureKeys[#captureKeys + 1] = { name = string.char(code), vk = code } end
for number = 1, 12 do captureKeys[#captureKeys + 1] = { name = "F" .. number, vk = 0x6F + number } end
for number = 0, 9 do captureKeys[#captureKeys + 1] = { name = "NUMPAD" .. number, vk = 0x60 + number } end

local function checkBindGuiCapture()
    if not guiAvailable or not bindGui.capture then return end
    if sampIsChatInputActive() or sampIsDialogActive() or isSampfuncsConsoleActive() then return end
    if wasKeyPressed(0x1B) then
        bindGui.capture = false
        bindGui.errorText = "Назначение клавиши отменено."
        return
    end

    for _, key in ipairs(captureKeys) do
        if wasKeyPressed(key.vk) then
            setGuiBuffer(bindGui.key, key.name)
            bindGui.capture = false
            bindGui.errorText = "Выбрана клавиша: " .. key.name
            return
        end
    end
end

if guiAvailable then
    bindGui.open = imgui.new.bool(false)
    bindGui.key = imgui.new.char[24]()
    bindGui.command = imgui.new.char[40]()
    bindGui.search = imgui.new.char[64]()
    bindGui.ammo = imgui.new.int(50)

    weaponGui.command = imgui.new.char[40]()
    weaponGui.name = imgui.new.char[128]()
    weaponGui.defaultAmmo = imgui.new.int(50)
    weaponGui.search = imgui.new.char[96]()

    settingsGui.openCommand = imgui.new.char[64]()
    settingsGui.timeout = imgui.new.int(8)
    settingsGui.maxAmmo = imgui.new.int(9999)
    settingsGui.defaultAmmo = imgui.new.int(50)

    local guiSetupOk, guiSetupError = pcall(function()
        imgui.OnFrame(
            function() return bindGui.open[0] end,
            function()
                -- Electric Ice theme: deep navy surfaces with electric-blue and cyan accents.
                local colors = {
                    { imgui.Col.WindowBg,       imgui.ImVec4(0.012, 0.025, 0.055, 0.995) },
                    { imgui.Col.ChildBg,        imgui.ImVec4(0.022, 0.048, 0.090, 0.985) },
                    { imgui.Col.PopupBg,        imgui.ImVec4(0.018, 0.040, 0.078, 1.000) },
                    { imgui.Col.Border,         imgui.ImVec4(0.105, 0.385, 0.620, 0.920) },
                    { imgui.Col.TitleBg,        imgui.ImVec4(0.012, 0.030, 0.068, 1.000) },
                    { imgui.Col.TitleBgActive,  imgui.ImVec4(0.022, 0.075, 0.135, 1.000) },
                    { imgui.Col.FrameBg,        imgui.ImVec4(0.030, 0.065, 0.115, 1.000) },
                    { imgui.Col.FrameBgHovered, imgui.ImVec4(0.040, 0.125, 0.205, 1.000) },
                    { imgui.Col.FrameBgActive,  imgui.ImVec4(0.045, 0.185, 0.295, 1.000) },
                    { imgui.Col.Button,         imgui.ImVec4(0.025, 0.190, 0.330, 1.000) },
                    { imgui.Col.ButtonHovered,  imgui.ImVec4(0.035, 0.300, 0.490, 1.000) },
                    { imgui.Col.ButtonActive,   imgui.ImVec4(0.045, 0.405, 0.640, 1.000) },
                    { imgui.Col.Header,         imgui.ImVec4(0.030, 0.205, 0.345, 0.960) },
                    { imgui.Col.HeaderHovered,  imgui.ImVec4(0.040, 0.300, 0.475, 1.000) },
                    { imgui.Col.HeaderActive,   imgui.ImVec4(0.045, 0.385, 0.590, 1.000) },
                    { imgui.Col.Separator,      imgui.ImVec4(0.080, 0.275, 0.430, 0.900) },
                    { imgui.Col.Text,           imgui.ImVec4(0.925, 0.965, 1.000, 1.000) },
                    { imgui.Col.TextDisabled,   imgui.ImVec4(0.510, 0.650, 0.770, 1.000) },
                }
                for _, item in ipairs(colors) do imgui.PushStyleColor(item[1], item[2]) end

                imgui.SetNextWindowSize(imgui.ImVec2(1080, 690), imgui.Cond.FirstUseEver)
                local visible = imgui.Begin(guiText("AutoGUN v" .. VERSION .. "  |  Electric Blue Control Center"), bindGui.open)
                if visible then
                    -- Compact left navigation rail.
                    imgui.BeginChild("##ag_sidebar", imgui.ImVec2(82, 0), true)
                    imgui.Spacing()
                    imgui.TextColored(imgui.ImVec4(0.22, 0.76, 1.00, 1.00), "AG")
                    imgui.TextDisabled(guiText("CONTROL"))
                    imgui.Separator()
                    imgui.Spacing()

                    local function drawSideTab(key, label)
                        local selected = panelGui.tab == key
                        if selected then
                            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.025, 0.250, 0.425, 1.000))
                            imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.035, 0.355, 0.565, 1.000))
                            imgui.PushStyleColor(imgui.Col.ButtonActive, imgui.ImVec4(0.045, 0.445, 0.680, 1.000))
                        end
                        local clicked = imgui.Button(guiText(label), imgui.ImVec2(-1, 44))
                        if selected then imgui.PopStyleColor(3) end
                        if clicked then
                            panelGui.tab = key
                            if key == "settings" then loadSettingsIntoGui() end
                        end
                        imgui.Spacing()
                    end

                    drawSideTab("overview", "HOME")
                    drawSideTab("weapons", "GUN")
                    drawSideTab("binds", "KEY")
                    drawSideTab("settings", "SET")
                    imgui.Separator()
                    imgui.Spacing()
                    imgui.TextDisabled(guiText("v" .. VERSION))
                    imgui.TextDisabled(guiText("timmu"))
                    imgui.EndChild()

                    imgui.SameLine()
                    imgui.BeginChild("##ag_main", imgui.ImVec2(0, 0), false)

                    -- Header / active indicator.
                    imgui.BeginChild("##ag_topbar", imgui.ImVec2(0, 76), true)
                    imgui.TextDisabled(guiText("AUTOGUN  /  CONTROL CENTER"))
                    local pageTitle = "Dashboard"
                    local pageSubtitle = "Обзор и быстрые действия"
                    if panelGui.tab == "weapons" then
                        pageTitle = "Оружие"
                        pageSubtitle = "Список и управление командами оружия"
                    elseif panelGui.tab == "binds" then
                        pageTitle = "Бинды"
                        pageSubtitle = "Горячие клавиши и быстрый вызов"
                    elseif panelGui.tab == "settings" then
                        pageTitle = "Настройки"
                        pageSubtitle = "Параметры работы AutoGUN"
                    end
                    imgui.TextColored(imgui.ImVec4(0.870, 0.945, 1.000, 1.000), guiText(pageTitle))
                    imgui.SameLine()
                    local activeColor = state.active and imgui.ImVec4(0.250, 0.720, 1.000, 1.000) or imgui.ImVec4(0.250, 0.790, 1.000, 1.000)
                    local activeText = state.active and "PROCESSING" or "ACTIVE"
                    imgui.TextColored(activeColor, guiText("STATUS: " .. activeText))
                    imgui.TextDisabled(guiText(pageSubtitle))
                    imgui.EndChild()

                    imgui.Spacing()

                    if panelGui.tab == "overview" then
                        -- Live statistics strip.
                        imgui.BeginChild("##ag_overview_stats", imgui.ImVec2(0, 112), true)
                        imgui.TextDisabled(guiText("LIVE STATISTICS"))
                        imgui.BeginChild("##ag_overview_weapons", imgui.ImVec2(245, 72), true)
                        imgui.TextDisabled(guiText("WEAPONS"))
                        imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), tostring(#weapons) .. "  " .. guiText("записей"))
                        imgui.TextDisabled(guiText("Сохранено в AutoGUN.ini"))
                        imgui.EndChild()
                        imgui.SameLine()
                        imgui.BeginChild("##ag_overview_binds", imgui.ImVec2(245, 72), true)
                        imgui.TextDisabled(guiText("KEY BINDINGS"))
                        imgui.TextColored(imgui.ImVec4(0.300, 0.680, 1.000, 1.000), tostring(#binds) .. "  " .. guiText("назначений"))
                        imgui.TextDisabled(guiText("Горячие клавиши"))
                        imgui.EndChild()
                        imgui.SameLine()
                        imgui.BeginChild("##ag_overview_state", imgui.ImVec2(0, 72), true)
                        imgui.TextDisabled(guiText("LIVE STATUS"))
                        local stateLabel = state.active and ("В ПРОЦЕССЕ / " .. tostring(state.step)) or "ГОТОВО К РАБОТЕ"
                        local stateColor = state.active and imgui.ImVec4(0.250, 0.720, 1.000, 1.000) or imgui.ImVec4(0.270, 0.800, 1.000, 1.000)
                        imgui.TextColored(stateColor, guiText(stateLabel))
                        imgui.TextDisabled(guiText(state.active and "Операция выполняется" or "Ожидание команды"))
                        imgui.EndChild()
                        imgui.EndChild()

                        imgui.Spacing()

                        -- Three quick-control cards.
                        imgui.BeginChild("##ag_action_weapon", imgui.ImVec2(410, 104), true)
                        imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("01  /  ARMORY"))
                        imgui.Text(guiText("Управление оружием"))
                        imgui.TextDisabled(guiText("Добавление, поиск и редактирование"))
                        if imgui.Button(guiText("ОТКРЫТЬ ОРУЖИЕ"), imgui.ImVec2(180, 30)) then
                            panelGui.tab = "weapons"
                        end
                        imgui.EndChild()
                        imgui.SameLine()
                        imgui.BeginChild("##ag_action_binds", imgui.ImVec2(0, 104), true)
                        imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), guiText("02  /  HOTKEYS"))
                        imgui.Text(guiText("Горячие клавиши"))
                        imgui.TextDisabled(guiText("Создание и настройка биндов"))
                        if imgui.Button(guiText("УПРАВЛЕНИЕ БИНДАМИ"), imgui.ImVec2(190, 30)) then
                            panelGui.tab = "binds"
                        end
                        imgui.EndChild()

                        imgui.Spacing()

                        -- Current operation / quick instructions.
                        imgui.BeginChild("##ag_current_operation", imgui.ImVec2(0, 155), true)
                        imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), guiText("CURRENT OPERATION"))
                        imgui.Separator()
                        if state.active then
                            imgui.TextColored(imgui.ImVec4(0.250, 0.720, 1.000, 1.000), guiText("ВЫДАЧА В ПРОЦЕССЕ"))
                            imgui.Text(guiText("Оружие: " .. tostring(state.name)))
                            imgui.Text(guiText("Количество: " .. tostring(state.ammo) .. " патр."))
                            imgui.TextDisabled(guiText("Этап: " .. tostring(state.step)))
                            if imgui.Button(guiText("ОСТАНОВИТЬ ВЫДАЧУ"), imgui.ImVec2(185, 31)) then
                                resetState()
                                warn("Выдача отменена")
                            end
                        else
                            imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), guiText("СИСТЕМА ГОТОВА"))
                            imgui.Text(guiText("Используй /команда количество или назначенную клавишу."))
                            imgui.TextDisabled(guiText("Для управления доступны вкладки слева."))
                        end
                        imgui.EndChild()

                        imgui.Spacing()
                        imgui.BeginChild("##ag_tip", imgui.ImVec2(0, 0), true)
                        imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("*  PRO TIP"))
                        imgui.TextDisabled(guiText("Все изменения сохраняются автоматически в AutoGUN.ini."))
                        imgui.TextDisabled(guiText("Команды и бинды продолжают работать, даже если GUI недоступен."))
                        imgui.EndChild()

                    elseif panelGui.tab == "weapons" then
                        imgui.BeginChild("##ag_weapon_list", imgui.ImVec2(350, 0), true)
                        imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("СПИСОК ОРУЖИЯ"))
                        imgui.SameLine()
                        imgui.TextDisabled("(" .. tostring(#weapons) .. ")")
                        imgui.SetNextItemWidth(-1)
                        imgui.InputText(guiText("Поиск по команде или названию...##ag_weapon_search"), weaponGui.search, ffi.sizeof(weaponGui.search))
                        if imgui.Button(guiText(scanState.active and "СКАНИРОВАНИЕ /GUN..." or "СКАНИРОВАТЬ СПИСОК /GUN"), imgui.ImVec2(-1, 30)) then
                            startGunScan()
                        end
                        if scanState.errorText ~= "" then
                            imgui.TextDisabled(guiText(scanState.errorText))
                        elseif #scanState.items > 0 then
                            imgui.TextDisabled(guiText("Найдено в /gun: " .. tostring(#scanState.items) .. " поз."))
                        end
                        imgui.Separator()
                        local query = lower(trim(getGuiBuffer(weaponGui.search)))
                        local shown = 0
                        if #weapons == 0 then
                            imgui.Spacing()
                            imgui.TextDisabled(guiText("Список оружия пуст."))
                            imgui.TextDisabled(guiText("Добавь первую запись справа."))
                        else
                            for index, weapon in ipairs(weapons) do
                                local haystack = lower(weapon.command .. " " .. weapon.name)
                                if query == "" or haystack:find(query, 1, true) then
                                    shown = shown + 1
                                    local selected = weaponGui.editingCommand == weapon.command
                                    local caption = "/" .. weapon.command .. "##ag_weapon_row_" .. tostring(index)
                                    if imgui.Selectable(guiText(caption), selected, 0, imgui.ImVec2(0, 32)) then
                                        setWeaponIntoGui(weapon)
                                    end
                                    imgui.TextDisabled("    " .. guiText(weapon.name .. "  |  " .. tostring(weapon.defaultAmmo or SETTINGS.defaultAmmo) .. " патр."))
                                    imgui.Spacing()
                                end
                            end
                            if shown == 0 then imgui.TextDisabled(guiText("Ничего не найдено.")) end
                        end
                        if #scanState.items > 0 then
                            imgui.Spacing()
                            imgui.Separator()
                            imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("НАЙДЕНО В /GUN"))
                            for index, item in ipairs(scanState.items) do
                                local scanMatch = query == "" or lower(item.display):find(query, 1, true) ~= nil
                                    or lower(item.name):find(query, 1, true) ~= nil
                                if scanMatch then
                                    if imgui.Selectable(guiText(item.display .. "##ag_scan_item_" .. tostring(index)), false, 0, imgui.ImVec2(0, 30)) then
                                        prepareNewWeaponGui()
                                        setGuiBuffer(weaponGui.name, item.name)
                                        weaponGui.errorText = "Название перенесено. Укажи команду и сохрани оружие."
                                    end
                                end
                            end
                        end
                        imgui.EndChild()

                        imgui.SameLine()
                        imgui.BeginChild("##ag_weapon_editor", imgui.ImVec2(0, 0), true)
                        if weaponGui.mode == "edit" then
                            imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), guiText("РЕДАКТИРОВАНИЕ ОРУЖИЯ"))
                        else
                            imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("НОВОЕ ОРУЖИЕ"))
                        end
                        imgui.Separator()
                        imgui.TextDisabled(guiText("КОМАНДА (БЕЗ /)"))
                        imgui.SetNextItemWidth(-1)
                        imgui.InputText(guiText("Например: de##ag_weapon_command"), weaponGui.command, ffi.sizeof(weaponGui.command))
                        imgui.TextDisabled(guiText("Только латиница, цифры и подчёркивание."))
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("ТОЧНОЕ НАЗВАНИЕ ИЗ /GUN"))
                        imgui.SetNextItemWidth(-1)
                        imgui.InputText(guiText("Например: Desert Eagle##ag_weapon_name"), weaponGui.name, ffi.sizeof(weaponGui.name))
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("КОЛИЧЕСТВО ПО УМОЛЧАНИЮ"))
                        imgui.SetNextItemWidth(155)
                        imgui.InputInt(guiText("##ag_weapon_default_ammo"), weaponGui.defaultAmmo)
                        imgui.SameLine()
                        imgui.TextDisabled(guiText("от 1 до " .. tostring(SETTINGS.maxAmmo)))
                        imgui.Spacing()
                        imgui.Separator()
                        if imgui.Button(guiText("СОХРАНИТЬ ОРУЖИЕ"), imgui.ImVec2(165, 37)) then
                            saveWeaponFromGui()
                        end
                        imgui.SameLine()
                        if imgui.Button(guiText("+ НОВОЕ"), imgui.ImVec2(105, 37)) then
                            prepareNewWeaponGui()
                        end
                        if weaponGui.mode == "edit" then
                            imgui.SameLine()
                            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.40, 0.10, 0.15, 1.00))
                            imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.60, 0.13, 0.19, 1.00))
                            imgui.PushStyleColor(imgui.Col.ButtonActive, imgui.ImVec4(0.72, 0.15, 0.21, 1.00))
                            if imgui.Button(guiText("УДАЛИТЬ"), imgui.ImVec2(95, 37)) then
                                deleteWeaponFromGui()
                            end
                            imgui.PopStyleColor(3)
                        end
                        imgui.Spacing()
                        imgui.Separator()
                        if weaponGui.errorText ~= "" then
                            local statusColor = imgui.ImVec4(0.270, 0.800, 1.000, 1.000)
                            if weaponGui.errorText:find("не ", 1, true) or weaponGui.errorText:find("Не ", 1, true)
                                or weaponGui.errorText:find("уже ", 1, true) or weaponGui.errorText:find("Сначала", 1, true) then
                                statusColor = imgui.ImVec4(1.00, 0.36, 0.40, 1.00)
                            end
                            imgui.TextColored(statusColor, guiText(weaponGui.errorText))
                        else
                            imgui.TextDisabled(guiText("Выбери запись слева или создай новую."))
                        end
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("При переименовании команды связанные бинды обновляются автоматически."))
                        imgui.EndChild()

                    elseif panelGui.tab == "binds" then
                        imgui.BeginChild("##ag_bind_list", imgui.ImVec2(350, 0), true)
                        imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("СПИСОК БИНДОВ"))
                        imgui.SameLine()
                        imgui.TextDisabled("(" .. tostring(#binds) .. ")")
                        imgui.SetNextItemWidth(-1)
                        imgui.InputText(guiText("Поиск по клавише или команде...##ag_bind_search"), bindGui.search, ffi.sizeof(bindGui.search))
                        imgui.Separator()
                        local query = lower(trim(getGuiBuffer(bindGui.search)))
                        local shown = 0
                        if #binds == 0 then
                            imgui.Spacing()
                            imgui.TextDisabled(guiText("Пока нет ни одного бинда."))
                            imgui.TextDisabled(guiText("Нажми «Новый бинд», чтобы создать первый."))
                        else
                            for index, bind in ipairs(binds) do
                                local haystack = lower(bind.key .. " " .. bind.command .. " " .. tostring(bind.ammo))
                                if query == "" or haystack:find(query, 1, true) then
                                    shown = shown + 1
                                    local selected = bindGui.editingKey == bind.key
                                    local caption = "[ " .. bind.key .. " ]    /" .. bind.command .. "    " .. tostring(bind.ammo) .. "##ag_bind_row_" .. tostring(index)
                                    if imgui.Selectable(guiText(caption), selected, 0, imgui.ImVec2(0, 36)) then
                                        loadBindIntoGui(bind)
                                    end
                                    local _, weapon = findWeapon(bind.command)
                                    if weapon then imgui.TextDisabled("    " .. guiText(weapon.name)) end
                                    imgui.Spacing()
                                end
                            end
                            if shown == 0 then imgui.TextDisabled(guiText("Ничего не найдено. Измени запрос.")) end
                        end
                        imgui.EndChild()

                        imgui.SameLine()
                        imgui.BeginChild("##ag_bind_editor", imgui.ImVec2(0, 0), true)
                        if bindGui.mode == "edit" then
                            imgui.TextColored(imgui.ImVec4(0.270, 0.800, 1.000, 1.000), guiText("РЕДАКТИРОВАНИЕ БИНДА"))
                        else
                            imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("НОВЫЙ БИНД"))
                        end
                        imgui.Separator()
                        imgui.TextDisabled(guiText("КЛАВИША"))
                        imgui.SetNextItemWidth(135)
                        imgui.InputText(guiText("##ag_key_input"), bindGui.key, ffi.sizeof(bindGui.key))
                        imgui.SameLine()
                        local captureLabel = bindGui.capture and "ОЖИДАНИЕ... (ESC - ОТМЕНА)" or "НАЗНАЧИТЬ КЛАВИШУ"
                        if imgui.Button(guiText(captureLabel), imgui.ImVec2(-1, 0)) then
                            bindGui.capture = true
                            bindGui.errorText = "Нажми нужную клавишу. ESC - отмена."
                        end
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("КОМАНДА ОРУЖИЯ"))
                        imgui.SetNextItemWidth(-1)
                        imgui.InputText(guiText("Например: de##ag_command_input"), bindGui.command, ffi.sizeof(bindGui.command))
                        imgui.TextDisabled(guiText("Укажи команду из /addgun, без символа /."))
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("КОЛИЧЕСТВО ПАТРОНОВ"))
                        imgui.SetNextItemWidth(155)
                        imgui.InputInt(guiText("##ag_ammo_input"), bindGui.ammo)
                        imgui.SameLine()
                        imgui.TextDisabled(guiText("от 1 до " .. tostring(SETTINGS.maxAmmo)))
                        imgui.Spacing()
                        imgui.Separator()
                        if imgui.Button(guiText("СОХРАНИТЬ ИЗМЕНЕНИЯ"), imgui.ImVec2(170, 38)) then
                            saveBindFromGui()
                        end
                        imgui.SameLine()
                        if imgui.Button(guiText("+ НОВЫЙ БИНД"), imgui.ImVec2(135, 38)) then
                            prepareNewBindGui()
                        end
                        if bindGui.mode == "edit" then
                            imgui.SameLine()
                            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.40, 0.10, 0.15, 1.00))
                            imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.60, 0.13, 0.19, 1.00))
                            imgui.PushStyleColor(imgui.Col.ButtonActive, imgui.ImVec4(0.72, 0.15, 0.21, 1.00))
                            if imgui.Button(guiText("УДАЛИТЬ"), imgui.ImVec2(95, 38)) then
                                deleteBindFromGui()
                            end
                            imgui.PopStyleColor(3)
                        end
                        imgui.Spacing()
                        imgui.Separator()
                        if bindGui.errorText ~= "" then
                            local statusColor = imgui.ImVec4(0.270, 0.800, 1.000, 1.000)
                            if bindGui.errorText:find("не ", 1, true) or bindGui.errorText:find("ошиб", 1, true) then
                                statusColor = imgui.ImVec4(1.00, 0.36, 0.40, 1.00)
                            end
                            imgui.TextColored(statusColor, guiText(bindGui.errorText))
                        else
                            imgui.TextDisabled(guiText("Выбери существующий бинд слева или создай новый."))
                        end
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("Все изменения автоматически сохраняются в AutoGUN.ini."))
                        imgui.EndChild()

                    elseif panelGui.tab == "settings" then
                        imgui.BeginChild("##ag_settings_panel", imgui.ImVec2(0, 0), true)
                        imgui.TextColored(imgui.ImVec4(0.250, 0.735, 1.000, 1.000), guiText("ПАРАМЕТРЫ СКРИПТА"))
                        imgui.TextDisabled(guiText("Изменения вступают в силу сразу после сохранения."))
                        imgui.Separator()
                        imgui.TextDisabled(guiText("КОМАНДА ОТКРЫТИЯ СПИСКА ОРУЖИЯ"))
                        imgui.SetNextItemWidth(260)
                        imgui.InputText(guiText("Например: /gun##ag_open_command"), settingsGui.openCommand, ffi.sizeof(settingsGui.openCommand))
                        imgui.TextDisabled(guiText("Команда, которую AutoGUN отправляет для открытия списка."))
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("ТАЙМАУТ ОЖИДАНИЯ (СЕКУНДЫ)"))
                        imgui.SetNextItemWidth(150)
                        imgui.InputInt(guiText("##ag_timeout"), settingsGui.timeout)
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("МАКСИМУМ ПАТРОНОВ ЗА ОДИН ЗАПРОС"))
                        imgui.SetNextItemWidth(150)
                        imgui.InputInt(guiText("##ag_max_ammo"), settingsGui.maxAmmo)
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("ПАТРОНЫ ПО УМОЛЧАНИЮ ДЛЯ НОВОГО ОРУЖИЯ"))
                        imgui.SetNextItemWidth(150)
                        imgui.InputInt(guiText("##ag_default_ammo"), settingsGui.defaultAmmo)
                        imgui.Spacing()
                        imgui.Separator()
                        if imgui.Button(guiText("СОХРАНИТЬ НАСТРОЙКИ"), imgui.ImVec2(195, 38)) then
                            saveSettingsFromGui()
                        end
                        imgui.SameLine()
                        if imgui.Button(guiText("ЗНАЧЕНИЯ ПО УМОЛЧАНИЮ"), imgui.ImVec2(205, 38)) then
                            setGuiBuffer(settingsGui.openCommand, "/gun")
                            settingsGui.timeout[0] = 8
                            settingsGui.maxAmmo[0] = 9999
                            settingsGui.defaultAmmo[0] = 50
                            settingsGui.errorText = "Значения по умолчанию загружены. Нажми «Сохранить настройки»."
                        end
                        imgui.Spacing()
                        imgui.Separator()
                        if settingsGui.errorText ~= "" then
                            local statusColor = imgui.ImVec4(0.270, 0.800, 1.000, 1.000)
                            if settingsGui.errorText:find("должен", 1, true) or settingsGui.errorText:find("должно", 1, true)
                                or settingsGui.errorText:find("Сначала", 1, true) or settingsGui.errorText:find("Не удалось", 1, true) then
                                statusColor = imgui.ImVec4(1.00, 0.36, 0.40, 1.00)
                            end
                            imgui.TextColored(statusColor, guiText(settingsGui.errorText))
                        else
                            imgui.TextDisabled(guiText("Конфигурация хранится в AutoGUN.ini."))
                        end
                        imgui.Spacing()
                        if imgui.Button(guiText("ПРОВЕРИТЬ ОБНОВЛЕНИЯ"), imgui.ImVec2(210, 36)) then
                            lua_thread.create(function()
                                checkForUpdate(true)
                            end)
                        end
                        imgui.Spacing()
                        imgui.TextDisabled(guiText("Версия " .. VERSION .. "  |  Автор timmu  |  GUI не обязателен для работы команд и биндов."))
                        imgui.EndChild()
                    end
                    imgui.EndChild() -- ##ag_main
                end
                imgui.End()

                for _ = 1, #colors do imgui.PopStyleColor() end
            end
        )
    end)

    if not guiSetupOk then
        guiAvailable = false
        print(toGameEncoding("[AutoGUN] GUI setup failed: " .. tostring(guiSetupError)))
    end
end

local function safeCallback(label, callback)
    return function(argument)
        local success, trace = xpcall(function()
            callback(tostring(argument or ""))
        end, function(message)
            return debug.traceback(tostring(message), 2)
        end)
        if not success then
            print(toGameEncoding("[AutoGUN] Ошибка " .. label .. ": " .. tostring(trace)))
            err(label .. " - ошибка. Подробности в moonloader.log")
        end
    end
end

local function registerControlCommand(command, callback)
    local called, result = pcall(sampRegisterChatCommand, command, safeCallback("/" .. command, callback))
    if not called or not result then
        print(toGameEncoding("[AutoGUN] Не удалось зарегистрировать /" .. command .. ": " .. tostring(result)))
        err("Не удалось подключить /" .. command)
        return false
    end
    return true
end

-- Проверка нажатий забиндженных клавиш.
local function checkBinds()
    if #binds == 0 then return end
    if guiAvailable and (bindGui.open[0] or bindGui.capture) then return end
    -- Не реагируем, пока игрок печатает в чат или открыт диалог/консоль.
    if sampIsChatInputActive() or sampIsDialogActive() or isSampfuncsConsoleActive() then return end

    for _, bind in ipairs(binds) do
        if wasKeyPressed(bind.vk) then
            local _, weapon = findWeapon(bind.command)
            if weapon then
                beginPurchase(weapon, tostring(bind.ammo))
            else
                err("Оружие /" .. bind.command .. " для бинда [" .. bind.key .. "] не найдено")
            end
            break
        end
    end
end

function main()
    -- The updater keeps AutoGUN.lua.autogun-backup next to the script until a
    -- successful reload; reaching main() means the current file loaded fine,
    -- so the leftover backup is stale and can be removed.
    os.remove(thisScript().path .. ".autogun-backup")

    repeat wait(0) until isSampAvailable()

    loadWeapons()

    lua_thread.create(function()
        wait(UPDATE_CHECK_DELAY_MS)
        checkForUpdate()
    end)

    registerControlCommand("addgun", addGun)
    registerControlCommand("delgun", deleteGun)
    registerControlCommand("listguns", listGuns)
    registerControlCommand("bindgun", bindGun)
    registerControlCommand("unbindgun", unbindGun)
    registerControlCommand("listbinds", listBinds)
    registerControlCommand("bindgui", openBindGui)
    registerControlCommand("gunui", openMainGui)
    registerControlCommand("gunscan", startGunScan)
    registerControlCommand("gunupdate", function() checkForUpdate(true) end)
    registerControlCommand("gunhelp", help)
    registerControlCommand("gunstop", function()
        if state.active then
            resetState()
            warn("Выдача отменена")
        else
            info("Сейчас ничего не выдаётся")
        end
    end)

    info(UI.white .. "AutoGUN v" .. VERSION .. " \xe7\xe0\xe3\xf0\xf3\xe6\xe5\xed" .. UI.muted .. " | " .. #weapons
        .. " \xee\xf0\xf3\xe6. | " .. #binds .. " \xe1\xe8\xed\xe4. | " .. UI.accent .. "/gunhelp")

    while true do
        wait(0)

        if guiAvailable and bindGui.capture then
            checkBindGuiCapture()
        else
            checkBinds()
        end

        -- Истёк срок ожидания серверного подтверждения: дальше сообщения не подменяем.
        purgeExpiredResponses()

        -- Both /gun requests are sent only from the main loop.
        if scanState.active and scanState.openPending then
            scanState.openPending = false
            scanState.started = nowMs()
            sampSendChat(SETTINGS.openCommand)
        end
        if scanState.active and elapsedMs(scanState.started) > SETTINGS.timeout * 1000 then
            scanState.active = false
            scanState.openPending = false
            scanState.errorText = "Таймаут сканирования: список /gun не появился."
            err("Таймаут сканирования: окно /gun не появилось")
        end

        if state.active and state.openPending then
            state.openPending = false
            state.started = nowMs()
            state.stepStarted = state.started
            sampSendChat(SETTINGS.openCommand)
        end

        if state.active and elapsedMs(state.started) > SETTINGS.timeout * 1000 then
            if state.step == "list" then
                err("Таймаут: список /gun не появился или оружие не найдено")
            else
                err("Таймаут: окно ввода количества не появилось")
            end
            resetState()
        end
    end
end

function sampev.onInitGame()
    resetState()
    serverResponseQueue = {}
    scanState.active = false
    scanState.openPending = false
    scanState.items = {}
    scanState.errorText = ""
    if guiAvailable then
        bindGui.capture = false
        bindGui.open[0] = false
    end
end
