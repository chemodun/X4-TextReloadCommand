---@diagnostic disable-next-line: unresolved-require
local ffi = require("ffi")
local C = ffi.C

local textReloadCommand = {
  configBlackboard = "$TextReloadCommandConfig",
  debugLevel = "none",
  chatReply = true,
  loader = nil,
}

-- level: a Lua Log API function name; the library is optional, so it is looked up at the call.
local function write(level, message, ...)
  if select("#", ...) > 0 then
    message = string.format(message, ...)
  end
  local log = _G[level] or DebugError
  log("TextReloadCommand: " .. message)
end

local function modText(id) return tostring(ReadText(1972092444, id)) end

function textReloadCommand.Error(message, ...) write("UIError", message, ...) end
function textReloadCommand.Info(message, ...) write("UIInfo", message, ...) end
function textReloadCommand.Debug(message, ...) if textReloadCommand.debugLevel ~= "none" then write("UIDebug", message, ...) end end
function textReloadCommand.Trace(message, ...) if textReloadCommand.debugLevel == "trace" then write("UITrace", message, ...) end end

function textReloadCommand.ReadConfig()
  local playerId = ConvertStringTo64Bit(tostring(C.GetPlayerID()))
  -- no player in the start menu and at the start of a load
  if playerId == 0 then return end
  local config = GetNPCBlackboard(playerId, textReloadCommand.configBlackboard)
  if type(config) ~= "table" then return end
  if config.debugLevel then
    textReloadCommand.debugLevel = tostring(config.debugLevel)
  end
  if config.chatReply ~= nil then
    textReloadCommand.chatReply = config.chatReply == 1 or config.chatReply == true
  end
  textReloadCommand.Trace("config read: debug level %s, chat reply %s", textReloadCommand.debugLevel, tostring(textReloadCommand.chatReply))
end

-- Vanilla's announcement buffer is drawn for everyone; the chat window redraws after ExecuteDebugCommand returns.
function textReloadCommand.Print(message, failed)
  local chat = __CORE_CHAT_WINDOW
  if type(chat) ~= "table" or type(chat.announcements) ~= "table" then
    textReloadCommand.Debug("chat window buffer missing, not printed: %s", message)
    return
  end
  local color = ColorText[failed and "text_negative" or "text_positive"]
  table.insert(chat.announcements, {
    -- Vanilla colors every wrapped line itself, so each word carries the color for the line it may start.
    text = (string.gsub(message, "%S+", function(word) return color .. word end)),
    prefix = color .. modText(1) .. ReadText(1001, 120) .. " ",
    timestamp = tostring(C.GetCurrentUTCDataTime() * 1000),
    announcement = true,
    teammessageoftheday = false,
  })
  local menu = Helper and Helper.getMenu and Helper.getMenu("ChatWindow")
  if menu then
    menu.messagesOutdated = true
  end
end

local EA = __ENGINE_ACCESS["1.02"]

local I32P = ffi.typeof("int32_t*")
local DB_T = ffi.typeof("void**")
local LOAD_T = ffi.typeof("bool(*)(void*, void*, uint8_t, uint8_t)")
-- std::string holding a short text. MSVC: inline buffer, size, capacity. libstdc++: pointer, size, inline buffer.
local PATH_T = {
  pe = ffi.typeof("struct { char buf[16]; uint64_t size; uint64_t cap; }"),
  elf = ffi.typeof("struct { char* text; uint64_t size; char buf[16]; }"),
}

local RECORD_VERSION = 1
local WINDOW = 0x10000
local STOPPED = "the game stopped during the last attempt on this build, not tried again"

local function i32(p) return ffi.cast(I32P, p)[0] end
local function hex(n) return string.format("0x%x", n) end

-- The startup text import at its call site. pe: mov rbx,[db]; lea rdx,"t/0001"; ...; mov rcx,rbx; call loader.
-- elf: lea rsi,"t/0001"; mov r12,[db]; call string; ...; mov rdi,r12; ...; call loader.
local SITE = {
  pe = {
    lea = 0x15, place = { [0x48] = 0, [0x8d] = 1, [0x15] = 2 }, skip = 7, receiver = { 0x48, 0x8b, 0xcb }, gaps = { 0 },
    zero = { { 0x45, 0x33, 0xc0 }, { 0x45, 0x33, 0xc9 } },
    pathHint = 0.861, siteHint = 0.645,
    near = function(base, o) return base[o - 7] == 0x48 and base[o - 6] == 0x8b and base[o - 5] == 0x1d end,
    db = function(base, site) return site + i32(base + site - 4) end,
  },
  elf = {
    lea = 0x35, place = { [0x48] = 0, [0x8d] = 1, [0x35] = 2 }, skip = 19, receiver = { 0x4c, 0x89, 0xe7 }, gaps = { 0, 3 },
    zero = { { 0x31, 0xd2 }, { 0x31, 0xc9 } },
    pathHint = 0.073, siteHint = 0.249,
    near = function(base, o) return base[o + 7] == 0x4c and base[o + 8] == 0x8b and base[o + 9] == 0x25 end,
    db = function(base, site) return site + 14 + i32(base + site + 10) end,
  },
}

local function match(p, bytes)
  for k = 1, #bytes do
    if p[k - 1] ~= bytes[k] then return false end
  end
  return true
end

local function cString(p, s)
  for k = 1, #s do
    if p[k - 1] ~= string.byte(s, k) then return false end
  end
  return p[#s] == 0
end

-- Build-independent: a real function, called with the two flags zeroed, and called again for the "t/0000" fallback.
-- Returns nil when the target is the loader, else the reason.
local function checkLoader(img, layout, site, call, loader)
  local base = img.base
  if not img.isStart(loader) then return "call target " .. hex(loader) .. " is not a function start" end
  local zeroFirst, zeroSecond
  for k = site + layout.skip, call - 1 do
    if match(base + k, layout.zero[1]) then zeroFirst = true end
    if match(base + k, layout.zero[2]) then zeroSecond = true end
  end
  if not (zeroFirst and zeroSecond) then return "flags not zeroed before the call at " .. hex(call) end
  local fallback
  for k = call + 5, call + 0x65 do
    if base[k] == 0x48 and base[k + 1] == 0x8d and base[k + 2] == layout.lea then
      local target = k + 7 + i32(base + k + 3)
      if EA.rangeOf(img.rdata, target, 8) and cString(base + target, "t/0000") then fallback = true end
    end
    if fallback and base[k] == 0xe8 and k + 5 + i32(base + k + 1) == loader then return nil end
  end
  return "no t/0000 call to the same target after " .. hex(call)
end

-- ffi.load and unlisted ffi.C symbols are blocked, so the image is found from a whitelisted export's address.
local function mapImage()
  local anchor = EA.findAnchor({ "GetPlayerID" })
  if not anchor then return nil, "no export to start from" end
  local img, why = EA.mapImage(anchor)
  if not img then return nil, why end
  textReloadCommand.Trace("image %s %s, code %s to %s", img.format, img.id, hex(img.text.from), hex(img.text.to))
  return img
end

-- fn(a, b) over [from, to) in windows, the ones nearest to the hint first.
local function ring(from, to, hint, fn)
  hint = math.max(from, math.min(to - 1, math.floor(hint)))
  local up, down = hint, hint
  while up < to or down > from do
    if up < to then
      local b = math.min(to, up + WINDOW)
      local found = fn(up, b)
      if found then return found end
      up = b
    end
    if down > from then
      local a = math.max(from, down - WINDOW)
      local found = fn(a, down)
      if found then return found end
      down = a
    end
  end
  return nil
end

-- A byte that is in no place of "t/000" lets the search step over six at once.
local PATH_SHIFT = {}
for c = 0, 255 do PATH_SHIFT[c] = 6 end
PATH_SHIFT[0x74], PATH_SHIFT[0x2f], PATH_SHIFT[0x30] = 5, 4, 1

-- The string "t/0001" whose last character lies in [a, b), or nil.
local function scanPath(base, a, b)
  local q = a
  while q < b do
    local c = base[q]
    if c == 0x31 and base[q - 1] == 0x30 and base[q - 2] == 0x30 and base[q - 3] == 0x30 and base[q - 4] == 0x2f
        and base[q - 5] == 0x74 and base[q - 6] == 0 and base[q + 1] == 0 then
      return q - 5
    end
    q = q + PATH_SHIFT[c]
  end
  return nil
end

-- The lea of "t/0001" at o, next to the load of the database.
local function isSite(base, layout, o, path)
  return base[o] == 0x48 and base[o + 1] == 0x8d and base[o + 2] == layout.lea and o + 7 + i32(base + o + 3) == path
      and layout.near(base, o)
end

-- The site whose lea lies in [a - 6, b), or nil. Every byte of that lea follows from where it stands (the
-- displacement is path - end of the lea), so one byte in seven is read and tested against its seven places.
local function scanSite(base, layout, path, a, b)
  local places = layout.place
  -- displacement of a lea starting at the read byte: low byte, and the three above it
  local displacement = (path - 7 - a) % 0x100000000
  local low = displacement % 256
  local high = (displacement - low) / 256
  local low3 = (low + 3) % 256
  -- every byte the upper three places can hold here; a lea up to six bytes back may carry into high + 1
  local marks, upper, held = { [0x48] = true, [0x8d] = true, [layout.lea] = true }, {}, { 0, 0, 0, 0, 0, 0 }
  local function mark()
    for i = 1, 6 do
      upper[held[i]] = nil
      marks[held[i]] = places[held[i]] and true or nil
    end
    local carried = high + 1
    held[1], held[2], held[3] = high % 256, math.floor(high / 256) % 256, math.floor(high / 65536) % 256
    held[4], held[5], held[6] = carried % 256, math.floor(carried / 256) % 256, math.floor(carried / 65536) % 256
    for i = 1, 6 do
      upper[held[i]] = true
      marks[held[i]] = true
    end
  end
  mark()
  for q = a, b - 1, 7 do
    local c = base[q]
    if marks[c] or c == low3 then
      local place = places[c]
      if place and isSite(base, layout, q - place, path) then return q - place end
      if upper[c] or c == low3 then
        for k = 3, 6 do
          if isSite(base, layout, q - k, path) then return q - k end
        end
      end
    end
    low, low3 = low - 7, low3 - 7
    if low3 < 0 then low3 = low3 + 256 end
    if low < 0 then
      low, high = low + 256, high - 1
      mark()
    end
  end
  return nil
end

local function decode(img, site)
  local base, layout = img.base, SITE[img.format]
  for j = site + layout.skip, site + layout.skip + 0x29 do
    if match(base + j, layout.receiver) then
      for _, gap in ipairs(layout.gaps) do
        local call = j + 3 + gap
        if base[call] == 0xe8 then
          local loader = call + 5 + i32(base + call + 1)
          local mismatch = checkLoader(img, layout, site, call, loader)
          if mismatch then return nil, mismatch end
          return { site = site, db = layout.db(base, site), loader = loader }
        end
      end
    end
  end
  return nil, "loader call not found after the t/0001 reference at " .. hex(site)
end

-- The constant data range holding a recorded string, and whether a recorded site lies in the code.
local function pathRange(img, path)
  return type(path) == "number" and EA.rangeOf(img.rdata, path - 1, 9) or nil
end

local function inText(img, site)
  return type(site) == "number" and site >= img.text.from + 13 and site < img.text.to - 0x100
end

-- The recorded string and call site, read again in place.
local function verify(img, rec)
  local base = img.base
  if rec.format ~= img.format or not (pathRange(img, rec.path) and inText(img, rec.site)) then return nil end
  if not (base[rec.path - 1] == 0 and cString(base + rec.path, "t/0001")) then return nil end
  if not isSite(base, SITE[img.format], rec.site, rec.path) then return nil end
  local found = decode(img, rec.site)
  if found then found.path = rec.path end
  return found
end

-- ffi.string stops at the first NUL whatever the length, so the image is read byte by byte: outward from where
-- the last build had the string and the call site, or from the usual place.
local function search(img, rec)
  local base, text, layout = img.base, img.text, SITE[img.format]
  local hinted = rec.format == img.format
  local function scan(a, b) return scanPath(base, a, b) end
  local first, hint = hinted and pathRange(img, rec.path) or nil, nil
  if first then
    hint = rec.path + 5
  else
    for _, r in ipairs(img.rdata) do
      if not first or r.to - r.from > first.to - first.from then first = r end
    end
    hint = first.from + (first.to - first.from) * layout.pathHint
  end
  local path = ring(first.from + 6, first.to - 1, hint, scan)
  for _, r in ipairs(img.rdata) do
    if not path and r ~= first then path = ring(r.from + 6, r.to - 1, r.from, scan) end
  end
  if not path then return nil, "string t/0001 not found" end

  hint = hinted and inText(img, rec.site) and rec.site or text.from + (text.to - text.from) * layout.siteHint
  local reason
  local found = ring(text.from + 13, text.to - 0x100, hint, function(a, b)
    while a < b do
      local site = scanSite(base, layout, path, a, b)
      if not site then return nil end
      local decoded
      decoded, reason = decode(img, site)
      if decoded then return decoded end
      a = site + 7
    end
    return nil
  end)
  if not found then return nil, reason or "no reference to t/0001 with the expected call site" end
  found.path = path
  return found
end

local function readRecord()
  local saved = __TEXT_RELOAD_COMMAND_ENGINE
  return type(saved) == "table" and saved or {}
end

local function writeRecord(rec)
  ---@diagnostic disable-next-line: global-in-non-module
  __TEXT_RELOAD_COMMAND_ENGINE = rec
  -- declared by vanilla; without it the record waits for the next uidata save
  pcall(function() C.SaveUIUserData() end)
end

-- The loader of this build, from the record when it still fits, else searched and recorded; nil and the reason.
function textReloadCommand.Locate(rec)
  local img, why = mapImage()
  if not img then return nil, why end
  local build = GetVersionString() .. " " .. img.id
  local cached = rec.build == build and rec.v == RECORD_VERSION
  if not cached then
    rec.reason, rec.called = nil, nil
  elseif rec.reason then
    return nil, tostring(rec.reason)
  end
  local found, reason
  if cached then found = verify(img, rec) end
  local how = found and "recorded" or "searched"
  if not found then found, reason = search(img, rec) end
  rec.build, rec.v = build, RECORD_VERSION
  if not found then
    rec.reason = reason
    return nil, reason
  end
  rec.site, rec.path, rec.format = found.site, found.path, img.format
  textReloadCommand.Debug("loader %s on %s: call site %s, text database %s, loader %s", how, img.id, hex(found.site),
    hex(found.db), hex(found.loader))
  return {
    db = ffi.cast(DB_T, img.base + found.db), load = ffi.cast(LOAD_T, img.base + found.loader), format = img.format,
  }
end

-- Returns nil on success, else the reason. The first use in a Lua state, and the first call on a build, run under a
-- saved mark: a mark still there at the next use means the game stopped inside, and that build is left alone.
function textReloadCommand.Reload()
  local unsupported = EA.unsupported()
  if unsupported then return unsupported end
  local loader, rec = textReloadCommand.loader, nil
  if not loader then
    rec = readRecord()
    local mark = GetVersionString() .. " " .. ffi.os .. "/" .. ffi.arch
    -- a newer record version tries once more
    if rec.pending == mark and (tonumber(rec.pendingBy) or math.huge) >= RECORD_VERSION then return STOPPED end
    rec.pending, rec.pendingBy = mark, RECORD_VERSION
    writeRecord(rec)
    local reason
    local ok, raised = pcall(function() loader, reason = textReloadCommand.Locate(rec) end)
    if not ok then loader, reason = nil, "error: " .. tostring(raised) end
    if not loader or rec.called or loader.db[0] == nil then
      rec.pending, rec.pendingBy = nil, nil
      writeRecord(rec)
      rec = nil
    end
    if not loader then return reason end
    textReloadCommand.loader = loader
  end
  if loader.db[0] == nil then return "text database pointer is null" end

  local path = PATH_T[loader.format]()
  ffi.copy(path.buf, "t/0001")
  path.size = 6
  if loader.format == "elf" then path.text = path.buf else path.cap = 15 end
  local loaded = loader.load(loader.db[0], path, 0, 0)
  if rec then
    rec.pending, rec.pendingBy, rec.called = nil, nil, true
    writeRecord(rec)
  end
  if not loaded then return "the engine reported a failed import" end

  -- Vanilla's ReadText wrapper (ego_detailmonitorhelper) caches every result, misses included.
  local cleared = 0
  if Helper and Helper.texts then
    for _ in pairs(Helper.texts) do cleared = cleared + 1 end
    Helper.texts = {}
  end
  textReloadCommand.Debug("%d cached ReadText results cleared", cleared)
  return nil
end

function textReloadCommand.OnReload()
  local reason
  local called, raised = pcall(function() reason = textReloadCommand.Reload() end)
  if not called then
    reason = tostring(raised)
  end
  if reason == nil then
    textReloadCommand.Info("texts reloaded")
    if textReloadCommand.chatReply then
      textReloadCommand.Print(modText(1000))
    end
  else
    textReloadCommand.Error("text reload failed: %s", reason)
    textReloadCommand.Print(string.format(modText(1001), reason), true)
  end
end

local debugLevels = { none = 90911, debug = 90912, trace = 90913 }
local switches = { on = 1, off = 0 }

-- Settings changed from chat are stored by MD in the config blackboard.
function textReloadCommand.OnCommand(parameter)
  local words = {}
  for word in string.lower(tostring(parameter or "")):gmatch("%S+") do
    words[#words + 1] = word
  end
  if #words == 0 then
    textReloadCommand.OnReload()
  elseif #words == 1 and debugLevels[words[1]] then
    textReloadCommand.debugLevel = words[1]
    AddUITriggeredEvent("TextReloadCommand", "config", { key = "debugLevel", value = words[1] })
    textReloadCommand.Info("debug level set to %s", words[1])
    textReloadCommand.Print(string.format(modText(1002), modText(debugLevels[words[1]])))
  elseif #words == 2 and words[1] == "reply" and switches[words[2]] then
    textReloadCommand.chatReply = switches[words[2]] == 1
    AddUITriggeredEvent("TextReloadCommand", "config", { key = "chatReply", value = switches[words[2]] })
    textReloadCommand.Info("chat reply set to %s", words[2])
    textReloadCommand.Print(modText(textReloadCommand.chatReply and 1004 or 1005))
  else
    textReloadCommand.Print(modText(1003))
  end
end

local commands = { reloadtext = true, rtx = true }

-- The chat window redraws right after the command returns; this flag makes that redraw refocus the input.
local function keepChatOpen()
  local menu = Helper and Helper.getMenu and Helper.getMenu("ChatWindow")
  if menu then
    menu.activateeditbox = true
    menu.lastInteraction = getElapsedTime()
  end
end

-- The chat window calls the global ExecuteDebugCommand; the engine logs an error for a command it does not know,
-- so ours are handled here and never passed on (sn_mod_support_apis wraps the same global, in either order).
local function wrapExecuteDebugCommand()
  local original = ExecuteDebugCommand
  ExecuteDebugCommand = function(command, parameter)
    local name = string.lower(tostring(command or ""))
    if commands[name] then
      textReloadCommand.Debug("/%s %s entered", name, tostring(parameter or ""))
      textReloadCommand.OnCommand(parameter)
      keepChatOpen()
      return
    end
    return original(command, parameter)
  end
end

-- The loader is located by the first reload, never here: a Lua state is built on every load.
local function init()
  RegisterEvent("TextReloadCommand.Reload", textReloadCommand.OnReload)
  RegisterEvent("TextReloadCommand.ConfigChanged", textReloadCommand.ReadConfig)
  textReloadCommand.ReadConfig()
  wrapExecuteDebugCommand()
end

init()
