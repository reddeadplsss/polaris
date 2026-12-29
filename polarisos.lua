-- POLARIS RADIO | CC:Tweaked + CC:CE Electric Computer
-- API reference: CC:CE cee/radio documentation.
-- Event layouts support current and legacy formats.

local VERSION = "2.0.0-alpha.1"
local BUILD = 44

-- Optional HTTPS URL containing a build number or the POLARIS source.
-- Leave blank to disable update checks.
local UPDATE_URL = ""

local FALLBACK_PIN_COUNT = 16
local EVENT_FORMAT = "legacy" -- "current" or "legacy"

if EVENT_FORMAT ~= "current" and EVENT_FORMAT ~= "legacy" then
  print("EVENT_FORMAT must be current or legacy.")
  return
end

if not cee then
  print("CC:CE API unavailable. Use an Electric Computer.")
  return
end

if type(cee.getModems) ~= "function"
  and type(cee.getModem) ~= "function" then
  print("CC:CE modem API unavailable.")
  return
end

-- =========================================================
-- MODEM DISCOVERY
-- =========================================================

local txModem, rxModem
local txPin, rxPin
local problems = {}

local function query(modem, method)
  if not modem or type(modem[method]) ~= "function" then
    return nil
  end

  local ok, value = pcall(modem[method])

  if ok then
    return value
  end

  return nil
end

local pinCount, txScore, rxScore
local function consider(modem, pin)
  if type(modem) ~= "table" and type(modem) ~= "userdata" then return end
  local role = tostring(query(modem, "getRole")):lower()
  if role == "tx" or role == "transmit" or role == "transmitter" then
    local score = query(modem, "canTransmit") and 2 or 1
    if score > txScore then txModem, txPin, txScore = modem, pin, score end
  elseif role == "rx" or role == "receive" or role == "receiver" then
    -- An unwired modem also reports rx. Prefer an attached, powered dish.
    local antenna = query(modem, "hasReceiveAntenna")
    local score = antenna == true and 2 or (antenna == false and 0 or 1)
    if antenna and query(modem, "isOn") == true then score = 3 end
    if score > rxScore then rxModem, rxPin, rxScore = modem, pin, score end
  end
end

local function scanPin(pin)
  if type(cee.getModems) == "function" then
    for _, pins in ipairs({pin, {pin}}) do
      local ok, list = pcall(cee.getModems, pins)
      if ok and type(list) == "table" and next(list) then
        if type(list.getRole) == "function" then
          consider(list, pin)
        else
          for _, modem in pairs(list) do consider(modem, pin) end
        end
        return
      elseif not ok and #problems == 0 then
        problems[1] = "Pin " .. pin .. ": " .. tostring(list)
      end
    end
  end
  if type(cee.getModem) == "function" then
    for index = 1, 32 do
      local ok, modem = pcall(cee.getModem, pin, index)
      if not ok or not modem then
        if index == 1 then
          ok, modem = pcall(cee.getModem, pin)
          if ok then consider(modem, pin) end
        end
        break
      end
      consider(modem, pin)
    end
  end
end

local function discover()
  txModem, rxModem, txPin, rxPin = nil, nil, nil, nil
  txScore, rxScore, problems = -1, -1, {}
  local count = query(cee, "getSignalCount")
  pinCount = type(count) == "number" and count >= 0 and count or FALLBACK_PIN_COUNT
  for pin = 1, pinCount do
    scanPin(pin)
    if txScore == 2 and rxScore == 3 then break end
  end
  if txModem or rxModem then problems = {} end
end

local function rxStatus()
  if not rxModem then return "NO RX" end
  local dish = query(rxModem, "hasReceiveAntenna")
  local power = query(rxModem, "isOn")
  if dish == false then return "NO DISH" end
  if power == false then return "RX OFF" end
  if query(rxModem,"isSilent")==true or query(rxModem,"getLevel")==0 then return "RX SILENT" end
  return dish and power and "RX OK" or "RX ?"
end

discover()

-- RADIO ERROR MESSAGES
-- =========================================================

local errors = {
  rx_modem = "This modem only receives.",
  tx_antenna_unpowered = "TX antenna has no power.",
  unpowered = "Modem has no power.",
  switched_off = "Modem is switched off.",
  silent = "Modem is silent.",
  not_sender = "This modem cannot send.",
  publish_off = "Publishing is disabled.",
  rate_limited = "Transmission rate limited. Try again.",
  no_receiver = "Check listening channel, power, aim and path."
}

local function explain(value)
  if value == nil or value == false or value == "" then
    return "Unknown error"
  end

  return errors[tostring(value)] or tostring(value)
end

-- =========================================================
-- DISPLAY NAME
-- =========================================================

local NAME_FILE = ".polaris_name"

local defaultName = "Computer " .. tostring(os.getComputerID())
local displayName = defaultName

local function validName(name)
  return type(name) == "string"
    and #name >= 1
    and #name <= 20
    and name:match("^[%w _%-]+$")
    and name:match("%S")
end

if fs.exists(NAME_FILE) then
  local file = fs.open(NAME_FILE, "r")

  if file then
    local saved = file.readLine()
    file.close()

    if validName(saved) then
      displayName = saved
    end
  end
end

local function changeName(name)
  if name == "" then
    return false, "Current name: " .. displayName
  end

  if name == "default" then
    name = defaultName
  end

  if not validName(name) then
    return false, "Use 1-20 letters, numbers, spaces, _ or -."
  end

  local ok, saved = pcall(function()
    local file = assert(fs.open(NAME_FILE, "w"))
    file.writeLine(name)
    file.close()
    return true
  end)

  if not ok or not saved then
    return false, "Could not save name."
  end

  displayName = name

  return true, "Display name: " .. name
end

-- =========================================================
-- HISTORY AND UPDATE CHECKER
-- =========================================================

local history = {}
local input = ""
local running = true

local scroll = 0
local updateState = "CHECK"

local MAX_HISTORY = 100

-- AIRWAVE: local station memory. No location, presence or beacon traffic.
local function clock()
  local minutes = math.floor(os.time() * 60) % 1440
  return string.format("%02d:%02d", math.floor(minutes / 60), minutes % 60)
end

local sweep, pulseTX, pulseRX, lastRX
local heard = {}
local function add(text, tag, color)
  text = tostring(text):gsub("%c"," ")
  local lower = text:lower()
  local warning = lower:find("failed") or lower:find("invalid") or lower:find("cannot")
      or lower:find("missing") or lower:find("unconfirmed") or lower:find("unknown")
  history[#history+1] = {time=clock(),text=text,tag=tag or "SYS",
      color=color or (warning and "e" or "8")}
  if #history > MAX_HISTORY then table.remove(history,1) end
end

-- Only software preferences are persisted. Knobs remain authoritative.
local config = ".polaris_config"
local interval = 3
local function readFile(path)
  local f = assert(fs.open(path, "r"))
  local data = f.readAll()
  f.close()
  return data
end

local function writeFile(path, data)
  local f = assert(fs.open(path, "w"))
  local ok, err = pcall(f.write, data)
  f.close()
  assert(ok, err)
  assert(readFile(path) == data, "File verification failed")
end

-- Preferences use a separate file so radio format, callsign and presets survive reset.
local prefs={file=".polaris_os_ui",page=1,index=1,values={},pages={
  {"Appearance",
    {"theme","Color theme","twilight frost ember aurora rose graphite"},
    {"header","Title bar","gradient solid"},
    {"accent","Incoming callsigns","ice violet pink mint gold"},
    {"self","Your callsign","mint violet ice pink gold"},
    {"avatars","Initial tiles","off on"},
    {"prompt","Typing prompt","> $ # + :"},
    {"blink","Cursor blink","on off"}},
  {"Chat",
    {"layout","Message layout","grouped compact"},
    {"group","Group same-minute chat","on off"},
    {"time","Chat timestamps","on off"},
    {"badges","Delivery badges","on off"},
    {"channel","Show channel on chat","auto always"},
    {"history","History rows (messages)","100 150 200 50"},
    {"scroll","Page step","5 3 8 1"}},
  {"Station",
    {"boot","Boot animation","on off"},
    {"pins","Show modem pins","off on"},
    {"meter","Signal margin","bars number off"},
    {"presence","Show station count","on off"},
    {"beacon","Beacon interval (sec)","30 45 60 15"},
    {"timeout","Receipt wait (sec)","8 12 20 5"},
    {"scan","Scan dwell (sec)","3 5 10 2"}}
}}
prefs.ink={violet="3",ice="9",pink="6",mint="5",gold="4"}
prefs.items={}
for _,page in ipairs(prefs.pages) do
  for i=2,#page do
    local item=page[i]
    prefs.items[item[1]]=item
    item.options={}
    for value in item[3]:gmatch("%S+") do item.options[#item.options+1]=value end
    prefs.values[item[1]]=item.options[1]
  end
end
local opt=prefs.values
function prefs.valid(k,v)
  if prefs.items[k] then
    for _,s in ipairs(prefs.items[k].options) do if s==v then return true end end
  end
end
if fs.exists(prefs.file) then
  local ok,body=pcall(readFile,prefs.file)
  if ok and type(body)=="string" then
    for k,v in body:gmatch("(%w+)=([^%s]+)") do if prefs.valid(k,v) then opt[k]=v end end
  else add("Settings unreadable. Using defaults.") end
end
function prefs.set(key,value)
  local reset=key=="reset"
  if not reset and not prefs.valid(key,value) then
    add(prefs.items[key] and ("Choose "..prefs.items[key][3]) or "Use /set or /set theme frost")
    return
  end
  local data={}
  for k,item in pairs(prefs.items) do
    data[#data+1]=k.."="..(reset and item.options[1] or k==key and value or opt[k])
  end
  table.sort(data)
  local ok=pcall(writeFile,prefs.file,table.concat(data,"\n"))
  if not ok then
    prefs.notice="Save failed. Check disk space."
    if not prefs.open and not prefs.inThemes then add(prefs.notice,"SYS","e") end
    return
  end
  if reset then for k,item in pairs(prefs.items) do opt[k]=item.options[1] end
  else opt[key]=value end
  prefs.refresh(reset or key=="theme")
  prefs.notice=reset and "Defaults restored" or key.." = "..value.." saved"
  if not prefs.open and not prefs.inThemes then add(prefs.notice,"SYS","5") end
end
function prefs.command(arg)
  local key,value=arg:lower():match("^(%w+)%s*(%S*)$")
  if arg=="" then prefs.open=true prefs.notice=nil
  else prefs.set(key or "",value) end
end
function prefs.handle(event,a,x,y)
  local function move(n) prefs.index=(prefs.index-1+n)%7+1 prefs.notice=nil end
  local function page(n) prefs.page=(prefs.page-1+n)%#prefs.pages+1 prefs.index=1 prefs.notice=nil end
  local function edit(n)
    local item=prefs.pages[prefs.page][prefs.index+1]
    for i,v in ipairs(item.options) do
      if v==opt[item[1]] then prefs.set(item[1],item.options[(i-1+n)%#item.options+1]) return end
    end
  end
  if event=="key" then
    if a==keys.backspace then prefs.open=false prefs.refresh(false)
    elseif a==keys.tab or a==keys.pageDown then page(1)
    elseif a==keys.pageUp then page(-1)
    elseif a==keys.up then move(-1)
    elseif a==keys.down then move(1)
    elseif a==keys.left then edit(-1)
    elseif a==keys.right or a==keys.enter or a==keys.numPadEnter then edit(1) end
  end
end


MAX_HISTORY=tonumber(opt.history)
if fs.exists(config) then
  local ok, data = pcall(readFile, config)
  local fmt, seconds
  if ok then fmt, seconds = data:match("^(%a+) (%d+)$") end
  seconds = tonumber(seconds)
  if (fmt == "legacy" or fmt == "current") and seconds and seconds >= 1 and seconds <= 60 then
    EVENT_FORMAT, interval = fmt, seconds
  else
    add("Unreadable config. Using defaults.")
  end
end

local function configure(arg)
  local fmt, seconds = arg:match("^(%a+)%s+(%d+)$")
  seconds = tonumber(seconds)
  if arg == "" then
    add("Format " .. EVENT_FORMAT .. " | scan " .. interval .. "s")
  elseif (fmt == "legacy" or fmt == "current") and seconds and seconds >= 1 and seconds <= 60 then
    local ok, err = pcall(writeFile, config, fmt .. " " .. seconds)
    if ok then
      EVENT_FORMAT, interval = fmt, seconds
      add("Saved. New interval starts after next scan.")
    else
      add("Save failed: " .. tostring(err))
    end
  else
    add("Usage: /config legacy|current 1-60")
  end
end

local function readBuild(body)
  if not body then return nil end
  local number = body:match("^%s*(%d+)%s*$")
    or ("\n" .. body):match("\n%s*local%s+BUILD%s*=%s*(%d+)%s*\n")
  return tonumber(number)
end

local installRequested,manualCheck = false,false
local function checkUpdate(install)
  if updateState == "WAIT" then return "Already checking for updates." end
  if UPDATE_URL == "" then
    updateState = "OFFLINE"
    return "OS alpha: install updates manually."
  end

  if not http or not http.request then
    updateState = "OFFLINE"
    return "HTTP is unavailable on this computer."
  end

  local ok, accepted = pcall(http.request, UPDATE_URL)

  if not ok or not accepted then
    updateState = "ERROR"
    return "Could not request update manifest."
  end

  manualCheck = install~=nil
  installRequested = install == true
  updateState = "WAIT"

  return "Checking for updates..."
end

-- =========================================================
-- Maintenance always targets the file actually launched by the shell.
local function maintenance(action)
  local path = shell.getRunningProgram()
  local ok, message = pcall(action, path)
  add(ok and message or ("Maintenance failed: " .. tostring(message)))
end

local function startup(path, mode)
  local launcher = "shell.run(" .. string.format("%q", "/" .. path:gsub("^/+", "")) .. ")\n"
  local target = "startup.lua"
  if mode == "off" then
    assert(fs.exists(target) and readFile(target) == launcher, "No matching POLARIS launcher")
    fs.delete(target)
    return "Startup disabled."
  end
  if mode ~= "on" then return "Usage: /startup on|off" end
  assert(not fs.exists("startup") and not fs.exists(target), "Existing startup left alone.")
  writeFile(target, launcher)
  return "Startup enabled. /startup off removes it."
end

local function replaceProgram(path, body, rollback)
  local backup, stage = path .. ".bak", path .. ".new"
  if rollback then body = readFile(backup) end
  assert(body:match("^%-%- POLARIS RADIO") and readBuild(body), "Need full POLARIS source.")
  if not rollback then
    assert(body:match("%-%- END POLARIS%s*$"), "Incomplete download or missing end marker")
  end
  local chunk, err = load(body, "@POLARIS", "t", {})
  assert(chunk, err) -- Compile only. Never execute the download here.
  assert(not fs.exists(stage), "Inspect existing " .. stage)
  writeFile(stage, body)
  if fs.exists(backup) then
    local n = 1
    while fs.exists(backup .. "." .. n) do n = n + 1 end
    fs.move(backup, backup .. "." .. n)
  end
  fs.move(path, backup)
  local moved, reason = pcall(fs.move, stage, path)
  if not moved then
    fs.move(backup, path)
    error("Restored original: " .. tostring(reason))
  end
  return "Saved build " .. readBuild(body) .. ". /exit and relaunch. Backup: " .. backup
end

-- Keep a bounded local trace. Never copy message bodies into the trace.
local trace, stats, latestTX = {}, {attempts=0,blocked=0,accepted=0,zero=0,failed=0,unknown=0,rx=0,duplicates=0}
local verbose = false
local function record(kind, text)
  local line = clock() .. " " .. kind .. " " .. text:gsub("%c"," ")
  trace[#trace+1] = line
  if #trace > 40 then table.remove(trace,1) end
  if verbose then add(text,kind,"4") end
end

-- The second return value explains nil. A false reading is real data.
local function inspect(target, method, ...)
  if not target then return nil,"no device" end
  local found, fn = pcall(function() return target[method] end)
  if not found then return nil,"lookup failed: " .. tostring(fn) end
  if type(fn) ~= "function" then return nil,"unsupported" end
  local ok, value = pcall(fn,...)
  if not ok then return nil,"call failed: " .. tostring(value) end
  if value == nil then return nil,"nil" end
  return value
end

local function reading(target, method, ...)
  local v, problem = inspect(target,method,...)
  if problem then
    if method=="getLastError" and problem=="nil" then return "none reported" end
    return problem
  end
  if method=="getLastError" and v=="" then return "empty response" end
  if type(v)=="number" and v%1~=0 then return string.format("%.2f",v) end
  return tostring(v)
end

local function lastFault(m)
  local raw = reading(m,"getLastError")
  return errors[raw] and (raw .. " / " .. errors[raw]) or raw
end

local function txRecord(kind,result,detail)
  stats[kind] = stats[kind]+1
  local line = "pin "..tostring(txPin or "-").." CH "..reading(txModem,"getChannel")
    .." "..kind.." | "..result
  if detail then line = line.." | "..detail end
  latestTX = clock().." "..line
  record("TX",line)
end

local function reportDebug(section)
  local lines = {}
  local function out(s) lines[#lines+1] = s end
  local all = section=="save"
  local function panel(key) return all or section==key end
  if section=="on" or section=="off" then
    verbose = section=="on"
    add("Live debug "..section..". /debug events for history.")
    return
  end
  if section=="clear" then
    trace,latestTX,lastRX,heard = {},nil,nil,{}
    for k in pairs(stats) do stats[k]=0 end
    add("Cleared local counters and radio records.")
    return
  end
  if section=="" or all then
    out("POLARIS "..VERSION.." / #"..os.getComputerID().." / "..clock())
    out("TX tries "..stats.attempts.." | blocked "..stats.blocked.." | failed "..stats.failed)
    out("Accepted sends "..stats.accepted.." | zero "..stats.zero.." | unknown "..stats.unknown)
    out("RX events "..stats.rx.." | "..(sweep and "scanning" or "fixed"))
    out("Duplicates ignored: "..stats.duplicates)
    out("Last TX: "..(latestTX or "no local attempts"))
    out("Last RX: "..(lastRX and (lastRX.time.." "..lastRX.info) or "no local events"))
    if not all then
      out("/debug tx | rx | pins | power | events")
      out("/debug on | off | save | clear")
      out("/link 5000 | /test sends one radio check")
    end
  end
  for _,role in ipairs({"tx","rx"}) do
    if panel(role) then
      local m,pin
      if role=="tx" then m,pin=txModem,txPin else m,pin=rxModem,rxPin end
      out(role:upper().." pin "..tostring(pin or "-"))
      if m then
        for _,key in ipairs({"getRole","getChannel","getMaxChannel","isOn","isSilent",
          "getLevel","getMaxLevel","hasTransmitAntenna","hasReceiveAntenna","canTransmit",
          "getFeedWatts","getWatts","getOutputWatts","getRange"}) do
          out(key.." = "..reading(m,key))
        end
        if role=="tx" then
          out("getLastMargin = "..reading(m,"getLastMargin"))
          out("getLastError = "..lastFault(m))
          out("Captured TX: "..(latestTX or "no local attempts"))
        else
          out("Duplicates ignored: "..stats.duplicates)
          out("Last received: "..(lastRX and lastRX.info or "none this session"))
        end
      else out("No modem selected. Check /debug pins.") end
    end
  end
  if panel("power") then
    out("Computer / rack power")
    for _,key in ipairs({"hasPower","isBusPowered","getPowerVoltage","getSupplyCurrent",
        "getDeliveredPower","getMaxPower","getPowerHeadroom"}) do
      out(key.." = "..reading(cee,key))
    end
    out("TX feed W "..reading(txModem,"getFeedWatts").." | RX feed W "..reading(rxModem,"getFeedWatts"))
    out("TX requested RF W "..reading(txModem,"getWatts"))
  end
  if panel("pins") then
    out("Local pins: "..reading(cee,"getSignalCount").." | scanning "..pinCount)
    for pin=1,pinCount do
      local roles = {}
      local function examine(m)
        roles[#roles+1] = reading(m,"getRole").."@"..reading(m,"getChannel")
      end
      local list,err = inspect(cee,"getModems",pin)
      if type(list)~="table" or not next(list) then
        local alt,problem = inspect(cee,"getModems",{pin})
        if type(alt)=="table" and next(alt) then list=alt
        elseif err and problem then err=err.." / "..problem end
      end
      if type(list)=="table" and next(list) then
        if type(list.getRole)=="function" then examine(list)
        else for _,m in pairs(list) do examine(m) end end
      else
        local single,reason = inspect(cee,"getModem",pin)
        if single then examine(single)
        elseif err and err~="nil" then roles[1]=err
        elseif reason and reason:find("failed") then roles[1]=reason end
      end
      out("P"..pin.." cable="..reading(cee,"isDataPin",pin).." "
        ..(#roles>0 and table.concat(roles,", ") or "no modem"))
    end
  end
  if panel("events") then
    out("Local trace | "..#trace.."/40 | "..(verbose and "live" or "quiet"))
    for _,line in ipairs(trace) do out(line) end
  end
  if all then
    local path = "polaris-debug-"..os.getComputerID()
    local n = 1
    while fs.exists(path.."-"..n..".txt") do n=n+1 end
    path=path.."-"..n..".txt"
    local ok,err=pcall(writeFile,path,table.concat(lines,"\n").."\n")
    if ok then add("Saved "..path) else add("Save failed: "..tostring(err)) end
  elseif #lines==0 then add("Unknown panel. Type /debug")
  else for _,line in ipairs(lines) do add(line,"DBG","4") end end
end

local function linkCheck(arg)
  local distance = tonumber(arg)
  if arg~="" and (not distance or distance<0 or distance>=math.huge or distance~=distance) then
    add("Usage: /link [distance in blocks]") return
  end
  local ch,rx=reading(txModem,"getChannel"),reading(rxModem,"getChannel")
  add("Local TX "..ch.." | RX "..rx.." | "..rxStatus())
  if sweep then add("Scanning. Stop before testing both ways.") end
  if ch~=rx then add("Local split tuning. Verify each direction.") end
  add("TX ready "..reading(txModem,"canTransmit").." | silent "..reading(txModem,"isSilent"))
  local r,err=inspect(txModem,"getRange")
  if type(r)=="number" then
    add(string.format("Flat-air reach %.0f blocks",r))
    if distance then add(string.format("Reach minus distance: %+.0f blocks",r-distance)) end
  else add("Range: "..tostring(err or "invalid reading")) end
  add("Last TX margin "..reading(txModem,"getLastMargin").." | "..lastFault(txModem))
  add("Check both dish directions, power and remote CH.")
  add("Use /test then /debug on both computers.")
end

-- MODEM STATUS
-- =========================================================

local fields = {
  {"Role", "getRole"},
  {"Channel", "getChannel"},
  {"On", "isOn"},
  {"Silent", "isSilent"}
}

local txFields = {
  {"Level", "getLevel"},
  {"Max level", "getMaxLevel"},
  {"Range", "getRange"},
  {"Last error", "getLastError"},
  {"Last TX margin", "getLastMargin"},
  {"TX antenna", "hasTransmitAntenna"},
  {"Can transmit", "canTransmit"}
}

local rxFields = {
  {"RX antenna", "hasReceiveAntenna"},
  {"Feed W", "getFeedWatts"}
}

local function status()
  local function report(title, modem, extra, pin)
    add(pin and (title .. " (pin " .. pin .. ")") or title)

    if not modem then
      add("  Not detected")
      return
    end

    for _, list in ipairs({fields, extra}) do
      for _, field in ipairs(list) do
        local value = field[2]=="getLastError" and lastFault(modem) or reading(modem,field[2])
        add("  " .. field[1] .. ": " .. tostring(value))
      end
    end
  end

  add("Local pins 1-" .. pinCount .. " | " .. rxStatus())
  report("TX MODEM", txModem, txFields, txPin)
  report("RX MODEM", rxModem, rxFields, rxPin)

  for _, problem in ipairs(problems) do
    add(problem)
  end
end

-- =========================================================
-- TRANSMISSION
-- =========================================================

-- A read-only example of pcall. "false" is a reading, nil means unknown.
local function probe(pin)
  if not pin or pin % 1 ~= 0 or pin < 1 or pin > pinCount then
    add("Usage: /probe 1-" .. pinCount)
    return
  end
  if type(cee.isDataPin) == "function" then
    local ok, wired = pcall(cee.isDataPin, pin)
    if ok then add("Pin " .. pin .. " data cable: " .. tostring(wired))
    else add("isDataPin failed: " .. tostring(wired)) end
  end
  local function report(m)
    add("Role " .. tostring(query(m, "getRole") or "?")
      .. " | CH " .. tostring(query(m, "getChannel") or "?"))
    for _, key in ipairs({"isOn","hasReceiveAntenna","hasTransmitAntenna","canTransmit"}) do
      local value = query(m, key)
      if value ~= nil then add(key .. "() = " .. tostring(value)) end
    end
  end
  if type(cee.getModems) == "function" then
    local ok, list = pcall(cee.getModems, pin)
    if not ok or type(list) ~= "table" or not next(list) then
      local alt, other = pcall(cee.getModems, {pin})
      if alt and type(other) == "table" then ok, list = true, other end
    end
    if ok and type(list) == "table" and next(list) then
      if type(list.getRole) == "function" then report(list)
      else for _, m in pairs(list) do report(m) end end
      return
    end
    if not ok then add("getModems failed: " .. tostring(list)) end
  end
  if type(cee.getModem) == "function" then
    local ok, m = pcall(cee.getModem, pin)
    if ok and m then report(m) return end
    if not ok then add("getModem failed: " .. tostring(m)) end
  end
  add("No modem returned on pin " .. pin)
end

-- A diagnostic pairs a measured condition with the next physical check.
local function diagnose()
  discover()
  add("Local scan: " .. pinCount .. " pins | " .. interval .. "s")
  for _, entry in ipairs({{"TX",txModem,txPin},{"RX",rxModem,rxPin}}) do
    local role, m, pin = entry[1], entry[2], entry[3]
    local prefix = role .. (pin and (" pin " .. pin) or "") .. ": "
    if not m then
      add(prefix .. "missing. Check local cable and modem wiring.")
    else
      local on = query(m, "isOn")
      local dish = query(m, role == "TX" and "hasTransmitAntenna" or "hasReceiveAntenna")
      local watts = query(m, "getFeedWatts")
      add(prefix .. "CH " .. tostring(query(m, "getChannel") or "?")
        .. " | feed " .. tostring(watts or "?") .. " W")
      if on == false then add(role .. " off. Check switch and power feed.") end
      if dish == false then add(role .. " dish missing. Check antenna cable.") end
      if role=="RX" and (query(m,"isSilent") or query(m,"getLevel")==0) then
        add("RX silent. Raise the receiver RF knob above zero.")
      end
      if on == nil or dish == nil then add(role .. " incomplete readings. Try /status.") end
      if role == "TX" then
        if query(m, "isSilent") or query(m, "getLevel") == 0 then
          add("Silent. Set /level above 0 to transmit.")
        elseif query(m, "canTransmit") == false and on then
          add("TX unavailable. Check TX antenna power.")
        end
        add("Last TX error: "..lastFault(m))
      end
    end
  end
  local a, b = query(txModem, "getChannel"), query(rxModem, "getChannel")
  if a and b and a ~= b then add("Channels differ. /channel sets both.") end
  for _, problem in ipairs(problems) do add(problem) end
  add("Compare the remote channel. Test both ways.")
end

-- CC:CE can deliver one send through multiple RX stations. The timestamp
-- and counter identify the submission, even for two identical chat lines.
-- PL1 is already hidden by older pairing clients. ACKs never trigger ACKs.
-- Use the bounded chat history as the pending table, including late replies.
local receipts={}
function receipts.label(r)
  if #r.peers==0 then
    if r.timer then return "Pending","8" end
    return "Unconfirmed","1"
  end
  return "Delivered #"..r.peers[1]..(#r.peers>1 and " +"..(#r.peers-1) or ""),"5"
end
function receipts.timeout(timer)
  if not timer then return false end
  for _,entry in ipairs(history) do
    local r=entry.receipt
    if r and r.timer==timer then
      r.timer=nil
      if query(txModem,"getChannel")==r.channel then receipts.power(r.channel) end
      return true
    end
  end
  return false
end
function receipts.accept(frame,sender,channel)
  local target,id=frame:match("^PL1|ACK|(%d+)|(%d+%-%d+)$")
  if not id or tonumber(target)~=os.getComputerID() or type(sender)~="number"
    or sender<0 or sender%1~=0 or sender==os.getComputerID() then return end
  for i=#history,1,-1 do
    local r=history[i].receipt
    if r and r.id==id and r.channel==channel then
      if r.seen[sender] or #r.peers>=64 then return end
      r.seen[sender]=true
      r.peers[#r.peers+1]=tostring(sender)
      r.timer=nil
      record("ACK","PC #"..sender.." CH "..channel.." / "..id)
      return
    end
  end
end
function receipts.reply(sender,channel,id)
  if type(sender)~="number" or sender<0 or sender%1~=0 or sender==os.getComputerID()
    or type(channel)~="number" or sweep or not txModem then return end
  if query(txModem,"getChannel")~=channel or not query(txModem,"canTransmit")
    or query(txModem,"isSilent") or query(txModem,"getLevel")==0 then return end
  local n,err=inspect(txModem,"transmit","PL1|ACK|"..sender.."|"..id)
  if type(n)~="number" or n<=0 then record("ACK","Reply failed: "..tostring(err or lastFault(txModem))) end
end
function receipts.list()
  local rows={}
  for i=#history,1,-1 do
    local entry=history[i]
    local r=entry.receipt
    if r then
      local status=#r.peers>0 and ("Delivered #"..table.concat(r.peers,", #")) or receipts.label(r)
      table.insert(rows,1,entry.time.." CH "..r.channel.." "..entry.text:sub(1,16).." / "..status)
      if #rows==5 then break end
    end
  end
  if #rows==0 then add("No recent accepted chat sends.") end
  for _,line in ipairs(rows) do add(line,"RC","3") end
end

function receipts.power(ch,id,manual)
  if not whiteout or type(whiteout.radioStatus)~="function" then
    if manual then add("PC state unknown. Server needs WHITEOUT Radio 0.1.4.","UNKNOWN","1") end
    return
  end
  if type(ch)~="number" then add("TX channel unavailable.","UNKNOWN","1") return end
  local line=inspect(whiteout,"radioStatus",ch,id or -1)
  if not manual and type(line)=="string" and line:find("PC #"..tostring(id).." ON",1,true) then
    add("At #"..id.." check POLARIS, /silent off and CH "..ch..".","NET","1")
  end
  line=tostring(line or "PC state unknown. Radio check failed.")
  local state=line:find("No remote RX",1,true) and "UNREACHABLE" or "UNKNOWN"
  if line:find("PC #",1,true) and not line:find(" / ",1,true) then
    if line:match("PC #%d+ ON$") then state="POWERED"
    elseif line:match("PC #%d+ OFF$") or line:match("PC #%d+ NO POWER$") then state="OFFLINE" end
  end
  if line:find(" / ",1,true) then
    for pc in line:gmatch("[^/]+") do
      local label=pc:match(" ON%s*$") and "POWERED" or (pc:match(" OFF%s*$") or pc:match(" NO POWER%s*$")) and "OFFLINE" or "UNKNOWN"
      add(pc:match("^%s*(.-)%s*$"),label,"3")
    end
  else add(line,state,state=="POWERED" and "5" or "1") end
end
local chatSerial=0
local function transmit(message)
  stats.attempts=stats.attempts+1
  local function block(reason)
    txRecord("blocked",reason)
    add("Cannot transmit: "..reason)
  end
  if sweep then return block("Scan active. Use /tune or /scan stop.") end
  if not txModem then return block("no TX modem detected.") end
  if query(txModem,"isSilent") or query(txModem,"getLevel")==0 then
    return block("silent. Use /level above 0.")
  end
  local ready,issue=inspect(txModem,"canTransmit")
  if ready~=true then
    if issue then return block("canTransmit: "..issue) end
    if query(txModem,"isOn")==false then return block("check switch and feed.") end
    if query(txModem,"hasTransmitAntenna")==false then return block("TX dish missing.") end
    return block("canTransmit=false. Check antenna power and /debug tx.")
  end

  local id,sendChannel=nil,query(txModem,"getChannel")
  local ok,result,reason=pcall(function()
    chatSerial=chatSerial+1
    id=string.format("%.0f-%d",os.epoch("utc"),chatSerial)
    return txModem.transmit("["..displayName.."] "..message.." {PL2:"..id.."}")
  end)
  -- Capture the hardware result before a different handle or send replaces it.
  local fault=lastFault(txModem)
  local margin=reading(txModem,"getLastMargin")
  local details="margin="..margin.." | error="..fault
  local channel=reading(txModem,"getChannel")
  if not ok or result==false or type(result)=="string" then
    local why=reason or result or fault
    txRecord("failed","return="..tostring(why),details)
    add("TX failed: "..explain(why))
  elseif type(result)=="number" and result<=0 then
    txRecord("zero","return="..result,details)
    add("TX unconfirmed ["..channel.."] "..fault.." | "..message)
    if fault:find("no_receiver",1,true) then receipts.power(sendChannel) end
  elseif type(result)=="number" then
    txRecord("accepted","return="..result,details)
    pulseTX=os.startTimer(0.8)
    add(message,displayName.." >"..tostring(sendChannel or channel),"5")
    prefs.chat(false)
    history[#history].receipt={id=id,channel=sendChannel,peers={},seen={},timer=os.startTimer(tonumber(opt.timeout))}
  else
    txRecord("unknown","return="..tostring(result),details)
    add("TX requested ["..channel.."] "..message)
  end
end

-- CHANNEL AND LEVEL SETTINGS
-- =========================================================

local function setOption(name, arg)
  local n = tonumber(arg)

  if not n or n ~= n or n == math.huge or n == -math.huge
    or n < 0 or n % 1 ~= 0 then

    add("Usage: /" .. name .. " number")
    return
  end

  local limitMethod = name == "channel" and "getMaxChannel" or "getMaxLevel"
  local limit = query(txModem, limitMethod) or math.huge
  if name == "channel" then
    limit = math.min(limit, query(rxModem, limitMethod) or math.huge)
  end
  if n > limit then
    add("Maximum " .. name .. " is " .. limit)
    return
  end

  local setter =
    name == "channel" and "setChannel" or "setLevel"

  local getter =
    name == "channel" and "getChannel" or "getLevel"

  local function apply(label, modem)
    if not modem then
      add(label .. " " .. name .. ": no modem detected")
      return
    end

    if type(modem[setter]) ~= "function" then
      add(label .. " modem does not support /" .. name)
      return
    end

    local ok, result, reason = pcall(modem[setter], n)

    if not ok or result == false or type(result) == "string" then
      add(label .. " change failed: " .. explain(reason or result))
    else
      local actual = query(modem, getter)

      add(label .. " " .. name .. ": "
        .. tostring(actual == nil and "unavailable" or actual))
    end
  end

  apply("TX", txModem)

  if name == "channel" then
    apply("RX", rxModem)
  end
end

-- =========================================================
-- COMMANDS
-- =========================================================

local presets, emergency = {}, nil
local memory = ".polaris_channels"
local function validChannel(n)
  return n and n >= 0 and n % 1 == 0 and n <= 2147483647
end
local function names()
  local result = {}
  for name in pairs(presets) do result[#result+1] = name end
  table.sort(result)
  return result
end

if fs.exists(memory) then
  local ok, data = pcall(readFile, memory)
  if ok and data then
    for line in data:gmatch("[^\r\n]+") do
      local name, value = line:match("^([%w_%-!]+) (%d+)$")
      local n = tonumber(value)
      if validChannel(n) then
        if name == "!" then emergency = n
        elseif #name <= 12 then presets[name] = n end
      else add("Skipped invalid preset.") end
    end
  else add("Cannot read station memory.") end
end

local function remember()
  local lines = {}
  if emergency then lines[1] = "! " .. emergency end
  for _, name in ipairs(names()) do
    lines[#lines+1] = name .. " " .. presets[name]
  end
  local ok, err = pcall(writeFile, memory, table.concat(lines, "\n") .. "\n")
  if not ok then add("Session only. Save failed: " .. tostring(err)) end
  return ok
end


local function stopScan(restore)
  if not sweep then return end
  local old = sweep
  sweep = nil
  if restore and old.channel == query(old.modem,"getChannel") then
    local ok = pcall(old.modem.setChannel, old.home)
    if not ok or query(old.modem,"getChannel") ~= old.home then
      add("RX restore failed. Check /status.")
      return
    end
  end
  add("Scan stopped. Check RX channel.")
end

local function stepScan()
  if not sweep then return end
  if rxPin ~= sweep.pin or rxStatus() ~= "RX OK"
      or query(rxModem,"getChannel") ~= sweep.channel then
    stopScan(false)
    add("RX changed. Manual tuning preserved.")
    return
  end
  sweep.index = sweep.index % #sweep.list + 1
  local n = sweep.list[sweep.index]
  sweep.modem = rxModem
  local ok = pcall(rxModem.setChannel, n)
  if not ok or query(rxModem,"getChannel") ~= n then
    stopScan(true)
    add("Cannot scan CH " .. n)
    return
  end
  sweep.channel, sweep.hold = n, false
  sweep.timer = os.startTimer(tonumber(opt.scan))
end

local function startScan()
  if sweep then stopScan(true) return end
  local home = query(rxModem,"getChannel")
  if rxStatus() ~= "RX OK" or not validChannel(home) then
    add("Scan needs a powered RX and dish.") return
  end
  local list, seen = {}, {}
  local limit = query(rxModem,"getMaxChannel") or math.huge
  for _, name in ipairs(names()) do
    local n = presets[name]
    if not seen[n] and n <= limit then
      list[#list+1], seen[n] = n, true
    end
  end
  if #list < 2 then add("Save two different RX channels first.") return end
  sweep = {home=home, channel=home, index=0, list=list, pin=rxPin, modem=rxModem}
  add("Scanning RX only. Other traffic can be missed.")
  stepScan()
end

local function tune(n)
  if not validChannel(n) then add("Unknown channel or preset.") return end
  stopScan(true)
  setOption("channel", n)
end

local function station(cmd, arg)
  local name, value = arg:upper():match("^([%w_%-]+)%s*(%d*)$")
  if cmd == "presets" then
    add("SAVED CHANNELS | Emergency " .. tostring(emergency or "unset"))
    for _, key in ipairs(names()) do add(key .. "  /  " .. presets[key]) end
  elseif cmd == "scan" then
    if arg == "stop" then stopScan(true)
    elseif arg == "" then startScan()
    else add("Usage: /scan or /scan stop") end
  elseif cmd == "emergency" then
    if arg == "" then
      if emergency then tune(emergency) else add("Set /emergency number first.") end
    elseif arg == "off" then
      emergency = nil
      if not remember() then return end
      add("Emergency preset cleared.")
    else
      local n = tonumber(arg)
      if not validChannel(n) or n > (query(rxModem,"getMaxChannel") or math.huge)
          or n > (query(txModem,"getMaxChannel") or math.huge) then
        add("Invalid emergency channel.") return
      end
      emergency = n
      if not remember() then return end
      add("Emergency CH " .. n .. " saved. /emergency to tune.")
    end
  elseif cmd == "tune" then
    tune(presets[arg:upper()] or tonumber(arg))
  elseif cmd == "delete" then
    if not presets[arg:upper()] then add("Unknown preset.") return end
    stopScan(true)
    presets[arg:upper()] = nil
    if not remember() then return end
    add("Removed " .. arg:upper())
  else
    if not name or #name > 12 or tonumber(name) then
      add("Usage: /save BASE [channel] | 1-12 letters, digits, - or _") return
    end
    local n = tonumber(value) or query(rxModem,"getChannel") or query(txModem,"getChannel")
    if not validChannel(n) or n > (query(rxModem,"getMaxChannel")
        or query(txModem,"getMaxChannel") or math.huge) then
      add("Invalid preset channel.") return
    end
    stopScan(true)
    presets[name] = n
    if not remember() then return end
    add("Saved " .. name .. " / CH " .. n)
  end
end

local function cycle(direction)
  local list = names()
  if #list == 0 then add("Use /save to create a preset.") return end
  local current = query(rxModem,"getChannel") or query(txModem,"getChannel")
  local pos = direction == 1 and 0 or 1
  for i,key in ipairs(list) do
    if presets[key] == current then pos = i break end
  end
  tune(presets[list[(pos-1+direction)%#list+1]])
end

local recall, cursor, draft = {}, nil, ""


-- Fixed, world-aligned dishes. Only the relative offset is kept in RAM.
-- CC:CE 1.0.0+86f9ab3: CEERadioLink.inBeam shifts the cone apex
-- behind the front face by (sqrt(3)-1)/2 times the dish width.
local aimOffset
local faces = {"EAST","WEST","UP","DOWN","SOUTH","NORTH"}
local function faceIndex(name)
  name = (name or ""):upper()
  for i,f in ipairs(faces) do
    if name==f or name==f:sub(1,1) then return i end
  end
end

local function aim(arg)
  local words = {}
  for word in arg:gmatch("%S+") do words[#words+1]=word end
  local a,b
  if arg=="clear" then
    aimOffset=nil
    add("Aim offset cleared.")
    return
  elseif words[1]=="check" then
    a,b=faceIndex(words[2]),faceIndex(words[3])
    if #words~=3 or not a or not b or not aimOffset then
      add("Enter coordinates first, then /aim check E W")
      return
    end
  elseif #words==6 or #words==8 then
    aimOffset=nil
    local v={}
    for i,word in ipairs(words) do
      local n=tonumber(word)
      if not n or n~=n or math.abs(n)>30000000 then
        add("Invalid coordinate or width.") return
      end
      if i>6 and n~=1 and n~=3 then
        add("Widths must be 1 or 3.") return
      end
      v[i]=n
    end
    local x,y,z=v[4]-v[1],v[5]-v[2],v[6]-v[3]
    if x==0 and y==0 and z==0 then add("Dish centers coincide.") return end
    aimOffset={x,y,z,v[7] or 1,v[8] or 1}
  elseif arg~="" or not aimOffset then
    add("/aim xA yA zA xB yB zB [widthA widthB]")
    add("A = TX center, B = RX center. Widths 1 or 3.")
    add("Example: /aim 0 80 0 5000 90 0 3 3")
    add("Then /aim check E W using actual fronts.")
    return
  end

  local x,y,z,wa,wb=table.unpack(aimOffset)
  local d=math.sqrt(x*x+y*y+z*z)
  local along={x,-x,y,-y,z,-z}
  local best=1
  for i=2,6 do if along[i]>along[best] then best=i end end
  local opposite=best%2==1 and best+1 or best-1
  local function offset(axis,width)
    local forward=axis+width*(math.sqrt(3)-1)/2
    local side2=math.max(0,d*d-axis*axis)
    local length=math.sqrt(forward*forward+side2)
    if length==0 then return 180 end
    return math.deg(math.acos(math.min(1,math.max(-1,forward/length))))
  end
  local possible=offset(along[best],wa)<=30 and offset(along[best],wb)<=30
  local function line(label,i,sign,width)
    local angle=offset(sign*along[i],width)
    local pass=angle<=30
    add(string.format("%s %s | %.2f deg | %s",label,faces[i],angle,pass and "IN" or "OUT"),
      "AIM",pass and "5" or "e")
    return pass
  end
  add(string.format("%.1f blocks | 30 deg limit | %dx%d",d,wa,wb),"AIM","3")
  add("Best fronts: A "..faces[best].." / B "..faces[opposite],"AIM","3")
  local okA=line("A TX",a or best,1,wa)
  local okB=line("B RX",b or opposite,-1,wb)
  if not possible then
    add("No fixed facing fits. Move a dish or use a relay.","AIM","e")
  elseif okA and okB then
    add(a and "Entered fronts fit. Try /test." or "Best fronts fit. Verify with /aim check.","AIM","5")
  else
    add("Rotate OUT dishes to the best fronts.","AIM","1")
  end
  local reach=query(txModem,"getRange")
  if type(reach)=="number" then
    add(string.format("Local TX reach minus distance: %+.0f",reach-d),"AIM",reach>=d and "8" or "e")
  end
end

-- The optional WHITEOUT Radio addon runs on the Minecraft server.
local function addon(method,...)
  if not whiteout or type(whiteout[method])~="function" then
    add("WHITEOUT Radio missing. Check server mods and restart this PC.","RF","e")
    return
  end
  local ok,result=pcall(whiteout[method],...)
  if not ok then add("Radio API failed: "..tostring(result),"RF","e")
  elseif type(result)=="table" then
    for _,line in ipairs(result) do add(tostring(line),"RF","3") end
  else add(tostring(result),"RF","3") end
end

local function steer(arg)
  local part,rest=arg:lower():match("^(%a+)%s+(.*)$")
  if part~="tx" and part~="rx" and part~="both" then part,rest="both",arg:lower() end
  if rest=="off" then addon("beam",part,0,0,0,true) return end
  local x,y,z=rest:match("^([+-]?%d+)%s+([+-]?%d+)%s+([+-]?%d+)$")
  if not x then add("Use /beam [tx|rx] X Y Z or /beam off") return end
  addon("beam",part,tonumber(x),tonumber(y),tonumber(z),false)
end

-- Physical CORE only. No fallback to the WHITEOUT world mailbox.
local corePath="/.polaris_core"
local coreID,route,waiting,retry
local serial=0
prefs.watch={file="/.polaris_watch",enabled=false}
if fs.exists(corePath) then
  local ok,s=pcall(readFile,corePath)
  if ok and s then
    local number,mode=s:match("^(%d+) (%a+)$")
    if mode=="radio" or mode=="wired" then coreID,route=tonumber(number),mode end
  end
end
-- Opt-in per rack and route. The server retains each item until /ack.
do
  local w=prefs.watch
  local ok,data=pcall(readFile,w.file)
  w.enabled=coreID~=nil and ok and data==coreID.." "..route
end
local function sendRequest(req)
  local function notice(text)
    if not req.auto then add(text) end
  end
  local fn,args
  if route=="wired" then
    fn,args=cee.fabricSend,{coreID,req.frame}
  else
    if sweep then notice("Stop scanning before mail.") return end
    local ch=query(txModem,"getChannel")
    if not ch or ch~=query(rxModem,"getChannel") or rxStatus()~="RX OK"
      or not query(txModem,"canTransmit") or query(txModem,"isSilent") then
      notice("Mail needs ready TX and RX on the same channel.") return
    end
    req.channel=ch
    fn,args=txModem.transmit,{req.frame}
  end
  if type(fn)~="function" then notice("Transport unavailable. Check /core.") return end
  local ok,result=pcall(fn,table.unpack(args))
  if not ok then notice("CORE request failed: "..tostring(result)) return end
  waiting=req
  req.timer=os.startTimer(8)
  if req.auto then return end
  if result==0 or result==false then notice("No arrival reported. Waiting for CORE.")
  else add("Awaiting rack #"..coreID.."...","MAIL","3") end
end
local function mailbox(cmd,arg,auto)
  local w=prefs.watch
  if cmd=="watch" then
    if arg=="" then
      add(w.enabled and ("CORE #"..coreID.." watch on / "..(w.status or "waiting")) or "Watch off. /watch on after /core ID")
      return
    end
    if arg~="on" and arg~="off" then add("Use /watch on or /watch off") return end
    if arg=="on" and not coreID then add("Set /core ID first.") return end
    local ok=pcall(function()
      if arg=="on" then writeFile(w.file,coreID.." "..route)
      elseif fs.exists(w.file) then fs.delete(w.file) end
    end)
    if not ok then add("Cannot save watch setting.") return end
    w.enabled,w.status,w.last=arg=="on",nil,nil
    w.timer=w.enabled and os.startTimer(5) or nil
    if waiting and waiting.auto then waiting=nil end
    add(w.enabled and "Inbox watch on. Checks once per minute." or "Inbox watch off.")
    return
  end
  if waiting and waiting.auto and not auto then waiting=nil end
  if cmd=="core" and arg=="" then
    add("Your PC #"..os.getComputerID().." | "..(coreID and ("CORE #"..coreID.." "..route) or "No rack configured"))
    add("/core ID [radio|wired] then /core ping")
    return
  end
  if waiting then add("A CORE request is pending.") return end
  if cmd=="core" and arg~="ping" then
    local id,mode=arg:match("^(%d+)%s*(%a*)$")
    id=tonumber(id)
    if mode=="" then mode="radio" end
    if not id or id>2147483647 or id==os.getComputerID() or (mode~="radio" and mode~="wired") then
      add("Usage: /core 7 radio or /core 7 wired") return
    end
    local ok=pcall(writeFile,corePath,id.." "..mode)
    if not ok then add("CORE settings write failed.") return end
    if coreID~=id or route~=mode then
      w.enabled,w.timer,w.last,w.status=false,nil,nil,nil
      pcall(function() if fs.exists(w.file) then fs.delete(w.file) end end)
    end
    coreID,route,retry=id,mode,nil
    add("CORE #"..id.." "..mode.." | /core ping") return
  end
  if not coreID then add("Set /core ID first. Use the rack's PC ID.") return end
  if cmd=="retry" then
    if retry then sendRequest(retry) else add("No unconfirmed request.") end
    return
  elseif cmd=="mail" then
    local recipient,body=arg:match("^(%d+) (.+)$")
    if not recipient or tonumber(recipient)>2147483647 or #body>180
      or tonumber(recipient)==coreID or tonumber(recipient)==os.getComputerID() then
      add("Use /mail otherPC text (1-180 characters)") return
    end
  elseif cmd=="core" then cmd,arg="ping",""
  elseif not arg:match("^%d+$") and not (arg=="" and (cmd=="inbox" or cmd=="outbox")) then
    add("Use a numeric message ID.") return
  end
  serial=serial+1
  local token=string.format("%.0f-%d",os.epoch("utc"),serial)
  sendRequest({token=token,auto=auto,cmd=cmd,arg=arg,frame="PCQ1|"..coreID.."|"..token.."|"..cmd.."|"..arg})
end

local function coreResponse(frame,sender,channel,mode)
  if type(frame)~="string" or not frame:match("^PC[QR]1|") then return false end
  local target,token,result=frame:match("^PCR1|(%d+)|([%d%-]+)|(.*)$")
  if tonumber(target)==os.getComputerID() and sender==coreID and mode==route then
    local req=waiting or retry
    if req and req.token==token and (mode=="wired" or req.channel==channel) then
      local w=prefs.watch
      if req.cmd=="inbox" and req.arg=="" then
        local count,id=result:match("^(%d+) waiting%. #(%d+)")
        if count then
          w.status=count.." waiting"
          if not req.auto or w.last~=result then
            add(result,"CORE","3")
            if req.auto then add("Kept on rack. /ack "..id.." removes it.","MAIL","5") end
          end
          w.last=result
        elseif result=="inbox empty." then
          w.last,w.status=nil,"empty"
          if not req.auto then add(result,"CORE","3") end
        else w.status="unexpected reply" add(result,"CORE","1") end
      else
        if req.cmd=="ack" and result:match("^Removed") then w.last,w.status=nil,"recheck due" end
        add(result,"CORE","3")
      end
      waiting,retry=nil,nil
    end
  end
  return true
end

local commands = {
  {"desk","","Open OS desktop (Insert)"},
  {"market","","Open marketplace /mk"},
  {"sell","qty item | terms","Offer goods"},
  {"buy","qty item | terms","Request goods"},
  {"sync","","Request local channel listings"},
  {"read","","Enlarge latest message"},
  {"themes","","Choose a color theme"},
  {"power","[PC ID]","Check reachable PCs"},
  {"settings","[key value|reset]","Menu or /set"},
  {"online","","Active stations on this channel"},
  {"who","","Known stations on this channel"},
  {"seen","name|#ID","Last contact this session"},
  {"ping","name|#ID","Check a two-way radio path"},
  {"silent","[on|off]","Mute beacons and ping replies"},
  {"uptime","","Time since POLARIS started"},
  {"pair","","Optional two-PC echo test on CH 120"},
  {"beam","[tx|rx] X Y Z","Steer signal or use off"},
  {"rf","","Inspect signal axes and power"},
  {"path","","Solo radio check on CH 120"},
  {"core","ID [radio|wired]","Select rack or ping"},
  {"watch","[on|off]","Automatic rack inbox checks"},
  {"retry","","Repeat unconfirmed CORE request"},
  {"receipts","","Last five accepted chat sends"},
  {"mail","ID text","Queue mail at CORE"},
  {"inbox","[ID]","Read oldest or by ID"},
  {"outbox","[ID]","List or inspect sent mail"},
  {"ack","ID","Remove read mail"},
  {"cancelmail","ID","Withdraw pending mail"},
  {"aim","[coordinates]","Check both dish fronts"},
  {"debug","[panel]","Counters, events, export"},
  {"link","[blocks]","Read local link conditions"},
  {"test","","Send ONE radio check"},
  {"keys","","Show keyboard shortcuts"},
  {"save","name [channel]","Remember RX or given channel"},
  {"tune","name|number","Tune TX and RX"},
  {"presets","","Show saved channels"},
  {"delete","name","Remove preset"},
  {"scan","[stop]","Listen on saved channels"},
  {"emergency","[number|off]","Tune, set or clear"},
  {"callsign","name","Alias for /name"},
  {"time","","Show world time"},
  {"log","","Last 20 received signals"},
  {"last","","Last received signal"},
  {"probe", "pin", "Inspect a single local pin"},
  {"diagnose", "", "Check wiring, power and tuning"},
  {"config", "[format seconds]", "Show or save scan settings"},
  {"startup", "on|off", "Manage boot launcher"},
  {"update", "[install]", "Check or install newer source"},
  {"rollback", "", "Restore previous program"},
  {"name", "display name", "Set local chat name"},
  {"channel", "number", "Change TX and RX channel"},
  {"level", "number", "Change transmit level"},
  {"rescan", "", "Find modems after rewiring"},
  {"status", "", "Show TX and RX modems"},
  {"clear", "", "Clear history"},
  {"aliases", "", "Show short commands"},
  {"help", "[command]", "Help or one command"},
  {"exit", "", "Close radio"}
}

-- Only the command word is expanded. Leave names and message text alone.
local shortcuts={
  {"on","online"},{"pg","ping"},{"ut","uptime"},{"sil","silent"},
  {"ch","channel"},{"lv","level"},{"t","test"},{"p","path"},
  {"pr","pair"},{"s","status"},{"d","debug"},{"dx","diagnose"},
  {"rs","rescan"},{"sc","scan"},{"sv","save"},{"tu","tune"},
  {"ps","presets"},{"em","emergency"},{"n","name"},{"cfg","config"},
  {"m","mail"},{"in","inbox"},{"out","outbox"},{"rt","retry"},
  {"up","update"},{"cls","clear"},{"h","help"},{"q","exit"},
  {"?","aliases"},{"rc","receipts"}
}
local aliases={set="settings"}
for _,item in ipairs(shortcuts) do aliases[item[1]]=item[2] end

local function showAliases()
  for i=1,#shortcuts,2 do
    local a,b=shortcuts[i],shortcuts[i+1]
    local left="/"..a[1].." "..a[2]
    add(b and string.format("%-17s/%s %s",left,b[1],b[2]) or left.."   /h ch for usage","KEY","3")
  end
end

local function help(arg)
  local key=arg:lower():gsub("^/","")
  key=aliases[key] or key
  for _,cmd in ipairs(commands) do
    if key=="" or key==cmd[1] then
      local usage="/"..cmd[1]
      for _,item in ipairs(shortcuts) do
        if item[2]==cmd[1] then usage=usage.." or /"..item[1] break end
      end
      if cmd[2]~="" then usage=usage.." "..cmd[2] end
      add(usage.." - "..cmd[3])
      if key~="" then return end
    end
  end
  add(key=="" and "/? shortcuts | /h ch for usage" or "Unknown command. /? for shortcuts")
end

-- Match local dish centers, never guess a destination from a distant PC.
local pairing,pathSide
local function checkPath(register,manual)
  if whiteout and type(whiteout.directPath)=="function" then
    if not register then addon("directPath") end
    return
  end
  if not whiteout or type(whiteout.path)~="function" then
    if manual then add("/path needs WHITEOUT Radio 0.1.2 on the server.") end
    return
  end
  if not pathSide then add("Run /pair on both PCs first.") return end
  local report,err=inspect(whiteout,"path",pathSide,register)
  if type(report)~="table" then add("Path test failed: "..tostring(err or report)) return end
  for _,line in ipairs(report) do add(tostring(line),"RF","3") end
end
local function beacon()
  if not pairing then return end
  if sweep or query(txModem,"getChannel")~=120 or query(rxModem,"getChannel")~=120 then
    pairing=nil add("Pair check stopped: channel changed.") return
  end
  if pairing.confirmed and pairing.extra==0 then pairing=nil return end
  if pairing.confirmed then pairing.extra=pairing.extra-1
  elseif pairing.left==0 then
    if pairing.peer then
      add("RX heard peer. No echo of our probe. Check local TX and remote RX via /rf.")
    elseif pairing.accepted then
      add("No reply. TX accepted a probe but no peer heard here. Check remote TX and local RX.")
    else
      add("No reply. No probe accepted. Last TX: "..tostring(pairing.last)..". Check /rf.")
    end
    checkPath(false,false)
    pairing=nil return
  end
  pairing.left=pairing.left-1
  local count,problem=inspect(txModem,"transmit","PL1|"..pairing.side.."|"..pairing.token.."|"..(pairing.peer or ""))
  local result
  if type(count)=="number" and count>0 then
    pairing.accepted=true
    result="accepted "..count
  elseif problem then result=problem
  else result=tostring(count).." "..reading(txModem,"getLastError") end
  if not pairing.confirmed then
    local attempt=12-pairing.left
    if attempt==3 then checkPath(false,false) end
    if result~=pairing.last or attempt%3==0 then
      add("Probe "..attempt.."/12 TX "..result.." | RX "..(pairing.peer and "peer heard" or "waiting"))
    end
    pairing.last=result
  end
  pairing.timer=os.startTimer(5)
end
local function pair(arg)
  if arg=="off" then pairing=nil steer("off") return end
  arg=arg:lower()
  local site,option=arg:match("^(%a+)%s+(%a+)$")
  if option=="all" or option=="reset" then arg=site end
  local side=({east=1,west=2})[arg]
  if arg~="" and not side then add("Use /pair [east|west|off]") return end
  pairing=nil
  if not whiteout or type(whiteout.beam)~="function" then
    add("WHITEOUT steering unavailable on server. No settings changed.") return
  end
  local ends={{3421,202,-9},{-2091,168,3}}
  if option=="reset" then
    local p=ends[3-side]
    addon("pairTx",p[1],p[2],p[3],false,true)
    return
  end
  -- A site argument is a fallback. Never aim at our own detected site.
  local detected
  local lines=inspect(whiteout,"diagnostics")
  for _,line in pairs(type(lines)=="table" and lines or {}) do
    local x,y,z=tostring(line):lower():gsub(",","."):match("center%s+([%d.-]+)%s+([%d.-]+)%s+([%d.-]+)")
    x,y,z=tonumber(x),tonumber(y),tonumber(z)
    if x and y and z then
      local found
      for i,p in ipairs(ends) do
        if (x-p[1])^2+(y-p[2])^2+(z-p[3])^2<=128^2 then found=i end
      end
      if not found or (detected and detected~=found) then
        add("Unknown station. Check /rf dish centers.") return
      end
      detected=found
    end
  end
  if detected and side and side~=detected then
    if option=="all" then add("Wrong local site. Check /rf before aiming all TX.") return end
    add("Corrected local site using dish coordinates.")
  end
  side=detected or side
  if not side then
    add("No location from /rf. At X 3421 use /pair east. At X -2091 use /pair west.")
    return
  end
  stopScan(true)
  discover()
  if not txModem or not rxModem then add("CC:CE cannot find "..(not txModem and "TX" or "RX").." modem. Check /diagnose.") return end
  if query(txModem,"canTransmit")~=true or query(txModem,"getLevel")==0 then
    add("TX not ready. Check /diagnose and TX level.") return
  end
  if query(rxModem,"getLevel")==0 then inspect(rxModem,"setLevel",1) end
  if rxStatus()~="RX OK" then add(rxStatus().." - check /diagnose") return end
  for _,m in ipairs({txModem,rxModem}) do
    if query(m,"getChannel")~=120 then inspect(m,"setChannel",120) end
    if query(m,"getChannel")~=120 then add("Channel change failed. Check /status.") return end
  end
  local status="Direct mode. Testing CH 120 echo."
  if type(whiteout.directPath)~="function" then
    local p=ends[3-side]
    local function point(target)
      return inspect(whiteout,"beam","both",target[1],target[2],target[3],false)
    end
    local result=point(p)
    -- If diagnostics omitted coordinates, WHITEOUT can still identify an
    -- exact TX self-hit. Retry the other known endpoint once, never in a loop.
    if not detected and not option and tostring(result):match("^tx: target coincides with antenna |") then
      side=3-side
      p=ends[3-side]
      add("Target was local. Trying opposite station.")
      result=point(p)
    end
    add("Local X "..ends[side][1].." -> target X "..p[1])
    -- An omni receiver needs no steering. Keep the selected modem checks
    -- above and require a real round trip even when several RX paths exist.
    local tx,rx=tostring(result):match("^tx: (.-) | rx: (.+)$")
    local function multiple(note)
      return (tonumber((note or ""):match("^expected one wired station, found (%d+)$") or "0") or 0)>1
    end
    if multiple(tx) then
      if type(whiteout.pairTx)~="function" then
        add("Multiple TX. WHITEOUT Radio 0.1.1 needed to select a CH 120 dish.") return
      end
      local note=inspect(whiteout,"pairTx",p[1],p[2],p[3],option=="all",false)
      if not note or not note:match("^TX aimed: %d+$") then
        add(note or "TX selection failed. Check /rf.")
        if note and note:find("Multiple ready",1,true) then
          add("Aim all ready CH 120 dishes only with /pair "..(side==1 and "east" or "west").." all")
        end
        return
      end
      add(note)
      tx="steered"
    end
    if tx~="steered" or not (rx=="no directional dish" or rx=="steered" or multiple(rx)) then
      add(result or "Steering failed. Check /rf.") return
    end
    status=multiple(rx) and "TX aimed. Multiple RX. Testing CH 120."
      or rx=="steered" and "Aimed both beams. Checking CH 120."
      or "TX aimed. RX omni. Checking CH 120."
  end
  pathSide=side
  checkPath(true,false)
  pairing={side=side,token=string.format("%d-%.0f",os.getComputerID(),os.epoch("utc")),left=12}
  add(status)
  beacon()
end
-- Discovery is scoped to the current channel. Never advertise positions.
-- PL1 keeps control packets out of the chat log on earlier pairing builds.
local net={peers={},replies={},me=os.getComputerID(),started=os.epoch("utc"),seq=0,
  file=".polaris_silent",activeMS=tonumber(opt.beacon)*3000}
net.quiet=fs.exists(net.file)
function net.age(ms)
  local sec=math.max(0,math.floor(ms/1000))
  if sec<60 then return sec.."s" end
  if sec<3600 then return math.floor(sec/60).."m "..sec%60 .."s" end
  return math.floor(sec/3600).."h "..math.floor(sec/60)%60 .."m"
end
function net.note(sender,ch,name,kind)
  if type(sender)~="number" or sender<0 or sender%1~=0 or sender==net.me
    or type(ch)~="number" or not validChannel(ch) or not validName(name) then return end
  for i,p in ipairs(net.peers) do
    if p.id==sender and p.ch==ch then table.remove(net.peers,i) break end
  end
  table.insert(net.peers,1,{id=sender,name=name,ch=ch,at=os.epoch("utc"),kind=kind})
  if #net.peers>64 then table.remove(net.peers) end
end
function net.list(ch,active)
  local now,rows=os.epoch("utc"),{}
  for _,p in ipairs(net.peers) do
    if p.ch==ch and (not active or now-p.at<=net.activeMS) then rows[#rows+1]=p end
  end
  return rows
end
function net.send(ch,body)
  if sweep or pairing then return false,"Scan or pair in progress" end
  if type(ch)~="number" or query(rxModem,"getChannel")~=ch or query(txModem,"getChannel")~=ch then
    return false,"Check TX/RX channel"
  end
  if rxStatus()~="RX OK" or not query(txModem,"canTransmit") or query(txModem,"isSilent")
    or query(txModem,"getLevel")==0 then return false,"Check /dx for modem readiness" end
  local n,err=inspect(txModem,"transmit","PL1|"..body.."|"..displayName)
  if type(n)=="number" and n>0 then return true end
  return false,err or lastFault(txModem)
end
function net.tick()
  if not net.quiet and not sweep and not pairing and not waiting and not net.pending then
    net.send(query(rxModem,"getChannel"),"HELLO")
  end
  net.timer=os.startTimer(tonumber(opt.beacon))
end
function net.control(frame,sender,ch)
  if #frame>100 or type(sender)~="number" or sender==net.me or sender<0 or sender%1~=0
    or type(ch)~="number" or sweep or query(rxModem,"getChannel")~=ch then return end
  local hello=frame:match("^PL1|HELLO|(.+)$")
  if hello then net.note(sender,ch,hello,"beacon") return end
  local op,target,token,name=frame:match("^PL1|(%u+)|(%d+)|(%d+%-%d+)|(.+)$")
  if tonumber(target)~=net.me or not validName(name) or #token>40 then return end
  if op=="PING" then
    if net.quiet then return end
    net.note(sender,ch,name,"ping")
    local now=os.epoch("utc")
    for i=#net.replies,1,-1 do
      local old=net.replies[i]
      if now-old.at>=8000 then table.remove(net.replies,i)
      elseif old.id==sender and old.ch==ch and old.token==token then return end
    end
    if #net.replies>=32 then return end
    net.replies[#net.replies+1]={id=sender,ch=ch,token=token,at=now}
    net.send(ch,"PONG|"..sender.."|"..token)
  elseif op=="PONG" then
    local p=net.pending
    if not p or p.ch~=ch or p.id~=sender or p.token~=token then return end
    net.pending=nil
    net.note(sender,ch,name,"reply")
    add("Reply from "..name.." #"..sender.." / "..math.max(0,os.epoch("utc")-p.at).." ms","ONLINE","5")
  end
end
function net.command(cmd,arg)
  local now=os.epoch("utc")
  if cmd=="uptime" then
    add("POLARIS uptime "..net.age(now-net.started).." / PC #"..net.me,"NET","3")
    return
  end
  if cmd=="silent" then
    arg=arg:lower()
    if arg=="on" then
      net.quiet=true
      if not pcall(writeFile,net.file,"on") then add("Silent now. Could not save preference.") return end
    elseif arg=="off" then
      if fs.exists(net.file) and not pcall(fs.delete,net.file) then add("Cannot remove silent setting.") return end
      net.quiet=false
    elseif arg~="" then add("Use /silent on|off") return end
    add(net.quiet and "Silent: no beacons or ping replies. Chat receipts still active."
      or "Discovery on. Callsign beacon every "..opt.beacon.."s.","NET","3")
    return
  end
  local ch=query(rxModem,"getChannel")
  if type(ch)~="number" then add("No RX channel. Check /dx.") return end
  local rows=net.list(ch,cmd=="online")
  if cmd=="online" or cmd=="who" then
    add("CH "..ch.." / "..displayName.." #"..net.me.." / "..(net.quiet and "SILENT" or "LOCAL"),"NET","3")
    if #rows==0 then add("No "..(cmd=="online" and "recent" or "known").." stations on CH "..ch) end
    for i=#rows,1,-1 do
      local p=rows[i]
      local active=now-p.at<=net.activeMS
      add(p.name.." #"..p.id.." / "..net.age(now-p.at).." ago",active and (p.kind=="chat" and "HEARD" or "ONLINE") or "LAST",active and "5" or "8")
    end
    return
  end
  if arg=="" then add("Use /"..cmd.." callsign or #ID") return end
  local id=tonumber(arg:match("^#?(%d+)$"))
  local hit
  for _,p in ipairs(rows) do
    if (id and p.id==id) or (not id and p.name:lower()==arg:lower()) then
      if hit then add("Shared callsign. Use /who then /"..cmd.." #ID") return end
      hit=p
    end
  end
  if cmd=="seen" then
    if hit then add(hit.name.." #"..hit.id.." / "..net.age(now-hit.at).." ago / "..hit.kind,"NET","3")
    else add("No contact this session on CH "..ch) end
    return
  end
  id=id or (hit and hit.id)
  if not id or id>2147483647 then add("Unknown station. Try /who or /ping #ID") return end
  if id==net.me then add("That is your own PC.") return end
  if net.pending then add("Ping pending. Wait up to 8s.") return end
  net.seq=net.seq+1
  local token=string.format("%.0f-%d",now,net.seq)
  local ok,why=net.send(ch,"PING|"..id.."|"..token)
  if not ok then add("Ping failed: "..tostring(why),"NET","1") receipts.power(ch,id) return end
  net.pending={ch=ch,id=id,at=now,token=token,timer=os.startTimer(8)}
  add("Pinging #"..id.." CH "..ch,"NET","3")
end

local function command(line)
  if line:sub(1, 1) ~= "/" then
    if line:match("%S") then
      transmit(line)
    end

    return
  end

  local cmd, arg = line:match("^/(%S+)%s*(.-)%s*$")
  cmd = cmd and cmd:lower()
  cmd = aliases[cmd] or cmd

  if prefs.os.command(cmd,arg) then return end
  if cmd=="themes" then prefs.themesMenu()
  elseif cmd=="power" then
    local id=tonumber(arg:match("^#?(%d+)$"))
    if arg~="" and (not id or id>2147483647) then add("Use /power or /power #0") return end
    receipts.power(query(txModem,"getChannel"),id,true)
  elseif cmd=="settings" then prefs.command(arg)
  elseif cmd=="online" or cmd=="who" or cmd=="seen" or cmd=="ping" or cmd=="silent" or cmd=="uptime" then
    net.command(cmd,arg)
  elseif cmd=="pair" then pair(arg)
  elseif cmd=="receipts" then receipts.list()
  elseif cmd=="beam" then pairing=nil steer(arg)
  elseif cmd=="path" then checkPath(false,true)
  elseif cmd=="rf" then
    add("This computer #"..os.getComputerID())
    addon("diagnostics")
  elseif cmd=="watch" or cmd=="core" or cmd=="retry" or cmd=="mail" or cmd=="inbox" or cmd=="outbox" or cmd=="ack" or cmd=="cancelmail" then
    mailbox(cmd,arg)
  elseif cmd=="read" then prefs.latest()
  elseif cmd=="aim" then aim(arg)
  elseif cmd=="debug" then reportDebug(arg:lower())
  elseif cmd=="link" then linkCheck(arg)
  elseif cmd=="test" then transmit("RADIO CHECK "..clock().." / reply if heard")
  elseif cmd == "save" or cmd == "tune" or cmd == "presets" or cmd == "delete"
      or cmd == "scan" or cmd == "emergency" then
    station(cmd,arg)
  elseif cmd == "keys" then
    add("Insert or /desk returns to OS. /mk Market") add("Tab focus | Arrows move | Enter select")
    add("Backspace returns. Home reads chat. End marks read.")
    add("PgUp/PgDn scroll | /last signal details")
  elseif cmd == "time" then
    add("World time " .. clock())
  elseif cmd == "log" then
    if #heard == 0 then add("Nothing heard yet.") end
    for _,record in ipairs(heard) do add(record.time .. " " .. record.info) end
  elseif cmd == "last" then
    add(lastRX and (lastRX.time .. " " .. lastRX.info) or "Nothing heard yet.")
  elseif cmd == "help" then
    help(arg)
  elseif cmd=="aliases" then
    showAliases()

  elseif cmd == "update" then
    if arg == "" or arg == "install" then
      add(checkUpdate(arg == "install"))
    else
      add("Usage: /update or /update install")
    end
  elseif cmd == "rollback" then
    maintenance(function(path) return replaceProgram(path, nil, true) end)
  elseif cmd == "startup" then
    maintenance(function(path) return startup(path, arg) end)
  elseif cmd == "config" then
    configure(arg)
  elseif cmd == "probe" then
    probe(tonumber(arg))
  elseif cmd == "diagnose" then
    diagnose()

  elseif cmd == "name" or cmd == "callsign" then
    local ok, message = changeName(arg)
    add(message)

  elseif cmd == "rescan" then
    discover()
    status()

  elseif cmd == "status" then
    status()

  elseif cmd == "clear" then
    history, lastRX, heard = {}, nil, {}
    prefs.unread,prefs.archive=0,{}
    local ok=pcall(function()
      for _,suffix in ipairs({".tmp",".bak",""}) do
        local file=prefs.path..suffix
        if fs.exists(file) then fs.delete(file) end
      end
    end)
    if ok then prefs.badLog,prefs.diskWarning=nil,nil end
    if not ok then add("Cannot erase saved chat. Check disk.") end

  elseif cmd == "exit" then
    stopScan(true)
    running = false

  elseif cmd == "channel" or cmd == "level" then
    if cmd == "channel" then stopScan(true) end
    setOption(cmd, arg)

  else
    add("Unknown command. /help")
  end
end

-- =========================================================
-- RADIO MESSAGE HANDLING
-- =========================================================

local function metric(value)
  if type(value) ~= "number" then
    return tostring(value or "?")
  end

  return (string.format("%.1f", value):gsub("%.0$", ""))
end

-- Bound the cache to 256 chat IDs. Do not guess based on text or timing.
local recentChat,chatSlots,nextSlot={},{},1
local function receive(payload, sender, channel, distance, margin)
  if type(payload)=="string" and payload:sub(1,4)=="PL1|" then
    if payload:sub(1,11)=="PL1|MARKET|" or payload:sub(1,9)=="PL1|MREQ|" then
      prefs.os.receive(payload,sender,channel)
      return
    end
    if payload:sub(1,8)=="PL1|ACK|" then receipts.accept(payload,sender,channel) return end
    if payload:match("^PL1|%u+|") then net.control(payload,sender,channel) return end
    local side,token,echo=payload:match("^PL1|([12])|(%d+%-%d+)|([%d%-]*)$")
    if pairing and channel==120 and tonumber(side)==3-pairing.side and #token<40 and not sweep
        and query(txModem,"getChannel")==120 then
      if not pairing.peer then add("Heard opposite station. Checking return path.") end
      pairing.peer=token
      if echo==pairing.token and not pairing.confirmed then
        add("Two-way link confirmed on CH 120.","SYS","5")
        pairing.confirmed=true
        pairing.extra=2
      end
    end
    return
  end
  if coreResponse(payload,sender,channel,"radio") then return end
  local receiptID
  local body = tostring(payload)

  local name, message =
    body:match("^%[([%w _%-]+)%] (.*)$")

  if name and validName(name) then
    local content,id=message:match("^(.*) {PL2:(%d+%-%d+)}$")
    if id and #id<=40 then
      local key=tostring(sender).."/"..tostring(channel).."/"..id
      if recentChat[key] then
        stats.duplicates=stats.duplicates+1
        record("DUP",key.." margin="..metric(margin))
        return
      end
      local old=chatSlots[nextSlot]
      if old then recentChat[old]=nil end
      chatSlots[nextSlot],recentChat[key]=key,true
      nextSlot=nextSlot%256+1
      receiptID=id
      body=content
    else
      body=message
    end
  else
    name = nil
  end

  local info = "#" .. tostring(sender) .. " CH " .. tostring(channel)
      .. " D " .. metric(distance) .. " M " .. metric(margin)
  if name then net.note(sender,channel,name,"chat") end
  stats.rx=stats.rx+1
  record("RX",info)
  lastRX = {time=clock(),channel=channel,margin=margin,info=info}
  heard[#heard+1] = lastRX
  if #heard > 20 then table.remove(heard,1) end
  pulseRX = os.startTimer(0.8)
  if sweep and channel == sweep.channel then
    sweep.hold, sweep.timer = true, os.startTimer(10)
  end
  add(body, (name or ("#" .. tostring(sender))) .. " <" .. tostring(channel),
    emergency and channel == emergency and "e" or "3")
  prefs.chat(true)
  if receiptID then receipts.reply(sender,channel,receiptID) end
end

-- UI STATE
-- =========================================================

local function snapshot()
  return {
    level = query(txModem, "getLevel"),
    tx = query(txModem, "canTransmit"),
    silent = query(txModem, "isSilent") or query(txModem, "getLevel") == 0,
    rx = rxStatus(),
    txPin = txPin, rxPin = rxPin,
    txChannel = query(txModem, "getChannel"),
    rxChannel = query(rxModem, "getChannel")
  }
end

local ui = snapshot()
function prefs.recover(fresh)
  if sweep then return end
  local ready=fresh.tx and not fresh.silent and fresh.rx=="RX OK" and fresh.txChannel and fresh.txChannel==fresh.rxChannel
  if not ready then
    if not prefs.outage then
      prefs.outage=true
      add("Radio not ready. Rechecking automatically. /dx","RF","1")
    end
  elseif prefs.outage then
    prefs.outage=false
    add("Radio ready again on CH "..fresh.rxChannel,"RF","5")
    if not net.quiet and not sweep and not pairing and not waiting and not net.pending then
      net.send(fresh.rxChannel,"HELLO")
    end
  end
end

-- =========================================================
-- TERMINAL UI
-- =========================================================

-- Twilight palette. Keep the terminal owner's colors for shell exit.
local palette={0xF2FAFF,0xFFB276,0x245A6A,0x99D7FF,0xFFB552,0x80F1C6,0xFFCA92,0x213C51,
               0xBCD4E1,0x6DD9E9,0x185473,0x17455E,0x435869,0x102738,0xFF978E,0x06131F}
prefs.themes={
  frost={"EBF9FF","FFB56E","226087","88DEFF","FFDC79","76F1C4","BDAAFF","223D53","A5BDCE","76FFE9","215679","164065","374D68","152C40","FF8A9F","0B1A29"},
  ember={"FFEEE2","FFBA75","AC4532","FFBC85","FFE392","BBEB80","FF967D","442B29","C6AA9E","FFE9AB","933D26","6C2A23","583D39","301E1D","FF8897","1E1415"},
  aurora={"EDFFF8","FFB06C","1B726E","89EBD3","FFE690","B6F889","BEB0FF","203E40","A2C6C3","92DDFF","126062","1C4756","30504C","112C31","FF8A9D","091B21"},
  rose={"FFF0FA","FFC186","AC467D","E7B1FF","FFDC8C","8BF2C5","FFA3CA","48273E","D4AFC8","9EE2FE","8C355F","632B58","57384A","311C2D","FF8D80","20121F"},
  graphite={"FAFAFA","FFC27B","525364","D1D5FF","FFE08A","86EBB3","F5B6DC","35363C","B4B5BD","99D8FF","43454F","2E3038","434550","202126","FF8989","121316"}}
local saved={}
local function paintTheme(restore)
  if not term.getPaletteColor or not term.setPaletteColor then return end
  for i,rgb in ipairs(palette) do
    local bit=2^(i-1)
    if restore then
      if saved[i] then pcall(term.setPaletteColor,bit,table.unpack(saved[i])) end
    else
      if prefs.themes[opt.theme] then rgb=tonumber(prefs.themes[opt.theme][i],16) end
      local ok,r,g,b=pcall(term.getPaletteColor,bit)
      if ok and r and g and b then
        saved[i]=saved[i] or {r,g,b}
        pcall(term.setPaletteColor,bit,rgb)
      end
    end
  end
end
local previousLine, inputWidth, inputRow
local function drawInput()
  local w, h = term.getSize()
  -- Leave one cell for the cursor when the message scrolls horizontally.
  local visible = input:sub(-math.max(1, w - 4))
  local line = (" "..opt.prompt.." " .. visible):sub(1,w)
  local start, finish = 1, w
  if inputWidth == w and inputRow == h then
    finish = math.max(#previousLine, #line)
    while start <= finish and line:byte(start) == previousLine:byte(start) do
      start = start + 1
    end
  end
  term.setBackgroundColor(colors.gray)
  term.setTextColor(colors.white)
  if start <= finish then
    term.setCursorPos(start,h)
    term.write(line:sub(start) .. string.rep(" ",finish-#line))
  end
  term.setCursorPos(math.min(w,#line+1),h)
  previousLine, inputWidth, inputRow = line,w,h
end

-- Each row is painted once unless its text or colors change.
local cache, width, height = {}, 0, 0
function prefs.refresh(repaint)
  if repaint then paintTheme(false) end
  cache,inputWidth={},nil
  MAX_HISTORY=tonumber(opt.history)
  while #history>MAX_HISTORY do table.remove(history,1) end
  if net.activeMS~=tonumber(opt.beacon)*3000 then
    net.activeMS=tonumber(opt.beacon)*3000
    net.timer=os.startTimer(tonumber(opt.beacon))
  end
end
-- The footer is a focusable toolbar. Panels keep the draft intact.
local nav={tabs={"Themes","Settings","Presets","Scan","Online","Menu"},index=1}
function nav.close()
  nav.panel,nav.focus=nil,nil
  prefs.refresh(false)
end
function nav.open(kind)
  nav.panel,nav.index,nav.focus=kind,1,nil
  nav.items={}
  prefs.notice=nil
  if kind=="Themes" then
    for i,name in ipairs(prefs.items.theme.options) do
      nav.items[i]={name:sub(1,1):upper()..name:sub(2),name}
      if name==opt.theme then nav.index=i end
    end
  elseif kind=="Presets" then
    for _,name in ipairs(names()) do
      nav.items[#nav.items+1]={name.."   CH "..presets[name],"/tune "..name}
    end
    if #nav.items==0 then nav.items={{"Save with /save BASE",""}} end
  else
    nav.items={{"Modem status","/status"},{"PC power and range","/power"},{"Check radio path","/path"},
      {"Last signal","/last"},{"Delivery receipts","/rc"},{"Known stations","/who"},
      {"Previous preset","prev"},{"Next preset","next"},{"Diagnostics","/dx"},
      {"Command shortcuts","/?"},{"Help","/help"},{"Keyboard controls","/keys"},{"OS desktop","/desk"},{"Marketplace","/mk"}}
  end
end
function nav.select(index)
  nav.focus=nil
  scroll=0
  local name=nav.tabs[index]
  if name=="Settings" then prefs.command("")
  elseif name=="Scan" then station("scan",sweep and "stop" or "") ui=snapshot()
  elseif name=="Online" then net.command("online","")
  else nav.open(name) end
end
function nav.action()
  local choice=nav.items[nav.index]
  if not choice then return end
  if nav.panel=="Themes" then
    prefs.inThemes=true
    prefs.set("theme",choice[2])
    prefs.inThemes=nil
    return
  end
  nav.close()
  scroll=0
  if choice[2]=="prev" or choice[2]=="next" then cycle(choice[2]=="prev" and -1 or 1)
  elseif choice[2]~="" then command(choice[2]) end
  ui=snapshot()
end

-- Each glyph has seven rows of five pixels. CC mosaics pack 2x3 pixels per cell.
nav.font={}
for code,hex in ([[
A0e11111f111111 B1e11111e11111e C0f10101010100f D1e11111111111e E1f10101e10101f F1f10101e101010
G0f10101311110f H1111111f111111 I0e04040404040e J0702020212120c K11121418141211 L1010101010101f
M111b1515111111 N11191513111111 O0e11111111110e P1e11111e101010 Q0e11111115120d R1e11111e141211
S0f10100e01011e T1f040404040404 U1111111111110e V11111111110a04 W1111111515150a X11110a040a1111 Y11110a04040404 Z1f01020408101f
a00000e010f110f b10101e1111111e c00000f1010100f d01010f1111110f e00000e111f100e f0609081c080808
g000f11110f010e h10101e11111111 i04000c0404040e j0200060202120c k101011121c1211 l0c04040404040e
m00001a15151515 n00001e11111111 o00000e1111110e p001e11111e1010 q000f11110f0101 r00001619101010
s00000f100e011e t08081c08080906 u0000111111110f v00001111110a04 w0000111115150a x0000110a040a11 y001111110f010e z00001f0204081f
00e11131519110e 1040c040404040e 20e11010204081f 31e01010e01011e 402060a121f0202 51f10101e01011e 60e10101e11110e 71f010204080808 80e11110e11110e 90e11110f01010e
.00000000000606 ,00000000000408 !04040404040004 ?0e110102040004 :00040000040000 -0000001f000000 /01010204081010
#0a0a1f0a1f0a0a '04040800000000 "0a0a0000000000 +0004041f040400 =00001f001f0000 _0000000000001f
(02040808080402 )08040202020408 [0e08080808080e ]0e02020202020e <01020408040201 >10080402040810 |04040404040404
]]):gmatch("(%S)(%x+)") do nav.font[code]=hex end
function prefs.latest()
  for i=#history,1,-1 do
    if history[i].tag:match(" [<>]%d+$") then return prefs.reader(history[i]) end
  end
  prefs.reader(history[#history])
end
function prefs.reader(entry)
  if not entry then return end
  nav.panel,nav.entry,nav.offset,nav.focus="Reader",entry,0,nil
end
function nav.render(w,h,row,split)
  local entry=nav.entry
  local cap=math.max(1,math.floor((w-2)/3))
  local page=math.max(1,math.floor((h-3)/3))
  local lines,text={},entry.text
  repeat
    local n=cap
    if #text>cap and text:sub(cap+1,cap+1)~=" " then
      n=text:sub(1,cap):match("^.*() ") or cap
    end
    lines[#lines+1]=text:sub(1,n)
    text=text:sub(n+1):gsub("^ ","")
  until text==""
  nav.offset=math.max(0,math.min(nav.offset,#lines-page))
  row(1,split(" "..entry.tag.."   "..entry.time," [ Back ] "),"0","b")
  row(2,split(" Large text"," "..(nav.offset+1).."-"..math.min(#lines,nav.offset+page).." / "..#lines.." "),"9","d")
  for y=3,h-1 do
    local str=lines[nav.offset+1+math.floor((y-3)/3)] or ""
    local t,runs=" ",{}
    for i=1,#str do
      local char=str:sub(i,i)
      local glyph=nav.font[char]
      for x=0,2 do
        local mask=0
        if glyph then
          for j=0,5 do
            local v,u=(y-3)%3*3+math.floor(j/2),2*x+j%2
            if v>=1 and v<=7 and u<5 and math.floor(tonumber(glyph:sub(2*v-1,2*v),16)/2^(4-u))%2==1 then
              mask=mask+2^j
            end
          end
        end
        if mask>=32 then mask=63-mask runs[#runs+1]={#t+1,1,"f","0"} end
        t=t..(not glyph and x==1 and (y-3)%3==1 and char or mask==0 and " " or string.char(128+mask))
      end
    end
    row(y,t,"0","f",nil,nil,runs)
  end
  term.setCursorBlink(false)
  term.setCursorPos(1,h)
  local hint=split(" < Older", "Newer > ")
  if w>=32 then hint=split(" < Older"..string.rep(" ",math.floor((w-26)/2)).."Up / Down","Newer > ") end
  if term.blit then term.blit(hint,string.rep("0",w),string.rep("7",w)) else term.write(hint) end
end
function nav.handle(event,a)
  if nav.panel=="Reader" then
    local w,h=term.getSize()
    if a==keys.enter or a==keys.backspace then nav.close()
    elseif event=="key" and (a==keys.up or a==keys.down) then nav.offset=nav.offset+(a==keys.up and -1 or 1)
    elseif a==keys.left or a==keys.right then
      local step=a==keys.left and -1 or 1
      for i,e in ipairs(history) do if e==nav.entry then prefs.reader(history[i+step]) break end end
    end
    return
  end
  if nav.panel then
    if a==keys.backspace then nav.close()
    elseif event=="key" and (a==keys.enter or a==keys.numPadEnter) then nav.action()
    elseif a==keys.up or a==keys.down or a==keys.tab or a==keys.left or a==keys.right then
      local delta=(a==keys.up or a==keys.left) and -1 or 1
      nav.index=(nav.index-1+delta)%#nav.items+1
    end
  elseif not nav.focus then nav.focus=1
  elseif a==keys.backspace then nav.focus=nil
  elseif a==keys.enter or a==keys.numPadEnter then nav.select(nav.focus)
  elseif a==keys.tab or a==keys.left or a==keys.right or a==keys.up or a==keys.down then
    nav.focus=(nav.focus-1+((a==keys.left or a==keys.up) and -1 or 1))%6+1
  end
end

prefs.themesMenu=function() nav.open("Themes") end
prefs.unread,prefs.archive,prefs.path=0,{},".polaris_chat"
-- Keep only chat, never commands, drafts, control packets or live receipt timers.
function prefs.restore()
  for _,suffix in ipairs({"",".bak",".tmp"}) do
    local path=prefs.path..suffix
    if fs.exists(path) then
      local ok,data=pcall(readFile,path)
      if ok and type(data)=="string" and data:sub(1,4)=="PL9\n" and data:sub(-4)=="END\n" then
        local valid,records=true,{}
        for line in data:sub(5,-5):gmatch("[^\n]+") do
          local time,ink,tag,text=line:match("^(%d%d:%d%d)\t(%x)\t([^%c]+ [<>]%d+)\t([^%c]*)$")
          if time then
            local e={time=time,color=ink,tag=tag,text=text}
            table.insert(records,e)
            if #records>MAX_HISTORY then table.remove(records,1) end
          else valid=false break end
        end
        if valid then
          prefs.badLog,prefs.archive=nil,records
          for _,e in ipairs(records) do table.insert(history,e) end
          if #records>0 then add("Saved chat above / "..#records.." messages") end
          if suffix~="" then
            -- Restore the verified snapshot before rotating out the backup.
            local restored=pcall(writeFile,prefs.path,data)
            if not restored then prefs.badLog,prefs.diskWarning=true,true end
          end
          return
        end
      end
      prefs.badLog=true
    end
  end
  if prefs.badLog then add("Saved chat unreadable. /clear resets it.") end
end
function prefs.saveChat()
  assert(not prefs.badLog)
  local rows={"PL9"}
  for _,e in ipairs(prefs.archive) do
    rows[#rows+1]=table.concat({e.time,e.color,e.tag,e.text},"\t")
  end
  local file=prefs.path
  local tmp,bak=file..".tmp",file..".bak"
  writeFile(tmp,table.concat(rows,"\n").."\nEND\n")
  if fs.exists(file) then
    if fs.exists(bak) then fs.delete(bak) end
    fs.move(file,bak)
  end
  fs.move(tmp,file)
  if fs.exists(bak) then fs.delete(bak) end
end
function prefs.chat(incoming)
  local e=history[#history]
  if incoming and (prefs.os.app~="radio" or nav.panel or nav.focus or prefs.open or scroll>0 or nav.boot) then
    prefs.unread=prefs.unread+1
  end
  table.insert(prefs.archive,e)
  while #prefs.archive>MAX_HISTORY do table.remove(prefs.archive,1) end
  if not pcall(prefs.saveChat) then prefs.diskWarning=true else prefs.diskWarning=false end
end
-- Rack-free market. A listing belongs to the CC:CE event sender on its own channel.
do
  local desk={app="home",index=1,filter=1,selected=1,notice="",stock={},seq=0,
    dirty=false,outbox={},nextPost=0}
  prefs.os=desk
  local file="/.polaris_market_"
  local DAY=86400000
  local function now() return os.epoch("utc") end
  local function trim(s) return s:match("^%s*(.-)%s*$") end
  local function clean(s,n)
    return type(s)=="string" and #s<=n and s:match("%S") and not s:find("[|%c]")
  end
  local function key(owner,ch,id) return owner..":"..ch..":"..id end
  local function parse(owner,ch,body,name)
    if type(owner)~="number" or owner<0 or owner%1~=0 or owner>2147483647 or type(ch)~="number"
      or not validChannel(ch) or not validName(name) then return end
    local id,kind,qty,item,price=body:match("^(%d+)|([SBX])|(%d+)|([^|]*)|([^|]*)$")
    if not id or #id~=13 or #qty>5 then return end
    local time=tonumber(id)
    if time>now()+30000 or time+DAY<=now() then return end
    if kind=="X" then
      if qty~="0" or item~="" or price~="" then return end
    elseif tonumber(qty)<1 or not clean(item,24) or not clean(price,36) then return end
    return {owner=owner,ch=ch,id=id,kind=kind,qty=tonumber(qty),item=item,price=price,
      name=name,body=body,key=key(owner,ch,id),expires=time+DAY}
  end
  local function prune()
    local count,mine=0,0
    local t=now()
    for k,v in pairs(desk.stock) do
      if t>=v.expires then desk.stock[k]=nil desk.dirty=true
      else
        count=count+1
        if v.owner==net.me and v.kind~="X" then mine=mine+1 end
      end
    end
    return count,mine
  end
  -- Write alternate snapshots and verify each one before announcing anything.
  local function save()
    local version=desk.seq+1
    local rows={}
    for _,v in pairs(desk.stock) do
      rows[#rows+1]=v.owner.."|"..v.ch.."|"..v.name.."|"..v.body
    end
    table.sort(rows)
    local data="PM1 "..version.." "..#rows.."\n"..table.concat(rows,"\n").."\nEND "..version
    local ok=pcall(writeFile,file..(version%2),data)
    if ok then desk.seq,desk.dirty,desk.disk=version,false,false
    else desk.disk=true end
    return ok
  end
  local function restore()
    local seen=false
    for slot=0,1 do
      if fs.exists(file..slot) then
        seen=true
        local ok,data=pcall(readFile,file..slot)
        if ok and type(data)=="string" and #data<=24000 then
          local rev,num,body,last=data:match("^PM1 (%d+) (%d+)\n(.*)\nEND (%d+)$")
          if rev and rev==last and tonumber(rev)>desk.seq and tonumber(num)<=128 then
            local records,count={},0
            for line in body:gmatch("[^\n]+") do
              local owner,ch,name,b=line:match("^(%d+)|(%d+)|([^|]+)|(.+)$")
              if owner then
                local entry=parse(tonumber(owner),tonumber(ch),b,name)
                if entry then records[entry.key]=entry end
                count=count+1
              end
            end
            if count==tonumber(num) then desk.stock,desk.seq=records,tonumber(rev) end
          end
        end
      end
    end
    if seen and desk.seq==0 then desk.locked,desk.disk=true,true end
  end
  restore()
  local function channel() return ui.rxChannel or ui.txChannel end
  local function ready(ch)
    return ch and not net.quiet and not sweep and not pairing and not waiting and not net.pending
      and ch==ui.rxChannel and ch==ui.txChannel and ui.tx and not ui.silent and ui.rx=="RX OK"
  end
  local function announce(v)
    if not ready(v.ch) then return false end
    local ok=net.send(v.ch,"MARKET|"..v.body)
    return ok
  end
  local function schedule(ch)
    local q={}
    for k,v in pairs(desk.stock) do
      if v.ch==ch and v.owner==net.me and v.expires>now() then q[#q+1]=k end
    end
    table.sort(q,function(a,b) return a>b end)
    desk.outbox=q
    if #q>0 then desk.resend=os.startTimer(1+net.me%4) end
  end
  function desk.receive(frame,owner,ch)
    if owner==net.me or type(owner)~="number" or owner<0 or owner>2147483647 or owner%1~=0
      or ch~=ui.rxChannel or type(ch)~="number" or #frame>160 or frame:find("%c") or sweep then return end
    local request=frame:match("^PL1|MREQ|(.+)$")
    if request then
      if validName(request) and ready(ch) and now()>=(desk.nextReply or 0) then
        desk.nextReply=now()+15000
        schedule(ch)
      end
      return
    end
    local body,name=frame:match("^PL1|MARKET|(.*)|([^|]+)$")
    if not body or desk.locked then return end
    local entry=parse(owner,ch,body,name)
    if not entry then return end
    local k=entry.key
    local old=desk.stock[k]
    if old and (old.kind=="X" or entry.kind~="X") then return end
    local total=prune()
    if not old then
      if total>=104 then return end
      local count=0
      for _,v in pairs(desk.stock) do if v.owner==owner then count=count+1 end end
      if count>=24 then return end
    end
    desk.stock[k]=entry
    desk.dirty=true
    save()
    if desk.detail==k and entry.kind=="X" then
      desk.detail,desk.confirm=nil,nil
      desk.notice="Withdrawn by seller"
    end
  end
  local function post(kind,quantity,item,trade)
    item,trade=trim(item),trim(trade)
    local ch=channel()
    if not ch then return false,"No channel. Check radio wiring." end
    if sweep or pairing then return false,"Stop scanning or pairing before posting." end
    if txModem and rxModem and ui.txChannel~=ui.rxChannel then return false,"Match TX and RX channels before posting." end
    if desk.locked then return false,"Market files damaged. Back up before repair." end
    if not quantity:match("^%d+$") or #quantity>5 or tonumber(quantity)<1 then return false,"Quantity must be 1 to 99999." end
    if not clean(item,24) or not clean(trade,36) then return false,"Item 1-24, terms 1-36. No | characters." end
    local count,mine=prune()
    if mine>=8 or count>=128 then return false,"Board full. Limit 8 active posts per PC." end
    local mineToday=0
    for _,v in pairs(desk.stock) do if v.owner==net.me then mineToday=mineToday+1 end end
    if mineToday>=24 then return false,"Daily limit reached. Try again later." end
    local stamp=now()
    while desk.stock[key(net.me,ch,("%.0f"):format(stamp))] do stamp=stamp+1 end
    local body=("%.0f"):format(stamp).."|"..kind.."|"..tonumber(quantity).."|"..item.."|"..trade
    local v=parse(net.me,ch,body,displayName)
    if not v then return false,"Invalid listing or station clock." end
    desk.stock[v.key]=v
    if not save() then desk.stock[v.key]=nil return false,"Save failed. Nothing sent." end
    desk.selected=1
    desk.filter=4
    return true,announce(v) and "Posted. Broadcast accepted." or "Saved locally. Sync when radio is ready."
  end
  local function withdraw(k)
    local v=desk.stock[k]
    if not v or v.owner~=net.me or v.kind=="X" or v.expires<=now() then return "Listing unavailable." end
    local dead=parse(net.me,v.ch,v.id.."|X|0||",displayName)
    if not dead then return "Listing expired." end
    desk.stock[k]=dead
    if not save() then desk.stock[k]=v return "Disk error. Still listed." end
    return announce(dead) and "Withdrawn. Broadcast accepted." or "Removed locally. Sync to notify others."
  end
  local function sync()
    local ch=channel()
    if not ready(ch) then return "Check channel, TX, RX and /silent off." end
    if now()<(desk.nextSync or 0) then return "Sync already requested. Wait 15s." end
    desk.nextSync=now()+15000
    schedule(ch)
    return net.send(ch,"MREQ") and "Sync requested. Listening for posts." or "No confirmed listener. Using cache."
  end
  function desk.tick(a)
    if a==desk.resend then
      desk.resend=nil
      local k=table.remove(desk.outbox,1)
      local v=desk.stock[k]
      if v and v.expires>now() then announce(v) end
      if #desk.outbox>0 then desk.resend=os.startTimer(3) end
    elseif a==desk.timer then
      prune()
      if desk.dirty and not desk.locked then save() end
      if desk.detail and not desk.stock[desk.detail] then
        desk.detail,desk.confirm,desk.notice=nil,nil,"Listing expired."
      end
      desk.timer=os.startTimer(30)
      if ready(channel()) and not desk.resend and now()>=desk.nextPost then
        schedule(channel())
        desk.nextPost=now()+300000
      end
    end
  end
  local function remaining(v)
    local m=math.max(1,math.ceil((v.expires-now())/60000))
    return m>=60 and math.floor(m/60).."h "..m%60 .."m" or m.." min"
  end
  local function list(filter)
    local result={}
    for _,v in pairs(desk.stock) do
      if v.kind~="X" and v.expires>now() and v.ch==channel() and
        (filter==1 or filter==2 and v.kind=="S" or filter==3 and v.kind=="B" or filter==4 and v.owner==net.me) then
        result[#result+1]=v
      end
    end
    table.sort(result,function(a,b) return a.id>b.id or a.id==b.id and a.owner<b.owner end)
    return result
  end
  function desk.open(app)
    desk.app,desk.notice,desk.form,desk.detail,desk.confirm=app,"",nil,nil,nil
    nav.panel,nav.focus,prefs.open=nil,nil,false
    if app=="radio" then prefs.unread,scroll=0,0 end
    prefs.refresh(false)
  end
  function desk.command(cmd,arg)
    if cmd=="desk" or cmd=="desktop" then desk.open("home")
    elseif cmd=="market" or cmd=="mk" then desk.open("market") desk.filter,desk.selected=1,1
    elseif cmd=="sync" then add(sync(),"TRADE","9")
    elseif cmd=="buy" or cmd=="sell" then
      local qty,item,terms=arg:match("^(%d+)%s+([^|]+)|(.+)$")
      if not qty then add("Use /"..cmd.." 16 Iron | 8 copper") return end
      local ok,msg=post(cmd=="sell" and "S" or "B",qty,item,terms)
      add(msg,"TRADE",ok and "9" or "1")
    else return false end
    return true
  end
  desk.timer=os.startTimer(30)
  local apps={"Radio","Marketplace","Stations","Settings","Exit to shell"}
  local filters={"All","Offers","Wanted","Mine"}
  local fields={"Item","Quantity","Trade terms"}
  local function activate(i)
    desk.index=i
    if i==1 then desk.open("radio")
    elseif i==2 then desk.open("market") desk.filter,desk.selected=1,1
    elseif i==3 then desk.open("stations") desk.station=1
    elseif i==4 then prefs.command("")
    elseif i==5 then desk.app="exit" end
  end
  function desk.handle(event,a)
    local key=event=="key" and a or false
    local char=event=="char" and a:lower() or ""
    local back=key==keys.backspace
    local enter=key==keys.enter or key==keys.numPadEnter
    local direction=(key==keys.up or key==keys.left) and -1 or (key==keys.down or key==keys.right or key==keys.tab) and 1 or 0
    -- Keys generate both key and char events. App shortcuts use only char.
    if desk.app=="home" then
      if direction~=0 then desk.index=(desk.index-1+direction)%#apps+1
      elseif enter then activate(desk.index)
      elseif char:match("^[1-5]$") then activate(tonumber(char)) end
    elseif desk.app=="exit" then
      if enter then stopScan(true) running=false elseif back then desk.open("home") end
    elseif desk.app=="stations" then
      local peers=net.list(channel(),false)
      if back then desk.open("home")
      elseif direction~=0 and #peers>0 then desk.station=(desk.station-1+direction)%#peers+1
      elseif enter and peers[desk.station] then
        local id=peers[desk.station].id
        desk.open("radio")
        net.command("ping","#"..id)
      end
    elseif desk.form then
      local form=desk.form
      local i=form.field
      if form.review then
        if back then form.review=false
        elseif enter then
          if form.reviewChannel~=channel() or channel()~=query(rxModem or txModem,"getChannel") then
            form.review=false desk.notice="Channel changed. Review again." return
          end
          local ok,msg=post(form.kind,form[2],form[1],form[3])
          desk.notice=msg
          if ok then desk.form=nil else form.review=false end
        end
      elseif key==keys.delete then desk.form=nil desk.notice="Draft discarded."
      elseif key==keys.tab or key==keys.left or key==keys.right then form.kind=form.kind=="S" and "B" or "S"
      elseif key==keys.up then form.field=math.max(1,i-1)
      elseif key==keys.down then form.field=math.min(3,i+1)
      elseif back then
        if #form[i]>0 then form[i]=form[i]:sub(1,-2)
        elseif i>1 then form.field=i-1
        elseif form[2]=="" and form[3]=="" then desk.form=nil end
      elseif event=="char" or event=="paste" then
        local limit=({24,5,36})[i]
        local val=form[i]..a
        if val:find("[|%c]") or (i==2 and val:find("%D")) then desk.notice="Invalid character."
        elseif #val>limit then desk.notice="Limit "..limit.." characters."
        else form[i]=val desk.notice="" end
      elseif enter then
        if i<3 then form.field=i+1
        elseif not clean(form[1],24) or not tonumber(form[2]) or tonumber(form[2])<1 or not clean(form[3],36) then desk.notice="Complete all three fields first."
        else form.review=true form.reviewChannel=channel() desk.notice="" end
      end
    elseif desk.detail then
      local v=desk.stock[desk.detail]
      if not v or v.kind=="X" or v.ch~=channel() or v.expires<=now() then
        desk.detail,desk.confirm,desk.notice=nil,nil,"Listing no longer available."
      elseif back then
        if desk.confirm then desk.confirm=nil else desk.detail=nil end
      elseif enter then
        if v.owner==net.me then
          if desk.confirm then desk.notice=withdraw(v.key) desk.detail,desk.confirm=nil,nil
          else desk.confirm=true end
        elseif input~="" then desk.notice="Finish your radio draft first."
        else
          input="@"..v.name.." #"..v.owner.." / "..v.item.." x"..v.qty.." - "
          cursor=nil
          desk.open("radio")
        end
      end
    elseif desk.app=="market" then
      local rows=list(desk.filter)
      if back then desk.open("home")
      elseif key==keys.left or key==keys.right or key==keys.tab then
        desk.filter=(desk.filter-1+direction)%4+1
        desk.selected,desk.notice=1,""
      elseif direction~=0 and #rows>0 then desk.selected=(desk.selected-1+direction)%#rows+1
      elseif char=="n" then desk.form={"","","",field=1,kind=desk.filter==3 and "B" or "S"} desk.notice=""
      elseif char=="r" then desk.notice=sync()
      elseif enter and rows[desk.selected] then desk.detail=rows[desk.selected].key desk.notice="" end
    end
  end
  function desk.draw(w,h,row,split)
    local app=desk.app
    local data={}
    local function put(y,text,ink,paper,runs) data[y]={text,ink or "0",paper or "f",runs} end
    local function fit(t,n) return #t<=n and t or t:sub(1,math.max(0,n-1)).."~" end
    local function pad(t,n) return (fit(t,n)..string.rep(" ",n)):sub(1,n) end
    local function block(y,text,ink)
      local len=w-4
      while #text>0 and y<h-2 do
        put(y,"  "..text:sub(1,len),ink)
        text=text:sub(len+1) y=y+1
      end
    end
    local foot=" Backspace  Desktop"
    local ch=channel()
    local count=#net.list(ch,true)
    local bad=not ui.tx or ui.silent or ui.rx~="RX OK" or ui.txChannel~=ui.rxChannel
    local state=net.quiet and "SILENT" or bad and "CHECK RADIO" or sweep and "SCANNING" or "READY"
    local function header(t)
      put(1,split(" "..t," CH "..(ch or "--").." "),"0","b")
    end
    local function selected(y,s,hot)
      put(y,(hot and " > " or "   ")..s,hot and "f" or "0",hot and "9" or "d")
    end
    if w<24 or h<11 then
      put(1,"POLARIS OS","9")
      put(3,"Use 24 x 11 or larger")
      foot=" Insert: desktop"
    elseif app=="home" then
      put(1,split(" * POLARIS OS"," "..clock().." "),"0","b",{{2,1,"4"}})
      put(2,split(" "..displayName.."  #"..net.me," "..state.." "),"8","d",{{w-#state,#state,bad and "4" or "5"}})
      local entries=list(1)
      local badges={prefs.unread>0 and prefs.unread.." unread" or "CH "..(ch or "--"),
        #entries.." posts",count.." heard","Customize",""}
      local roomy=h>=17
      local base=roomy and 5 or 4
      local stride=roomy and 2 or 1
      if roomy then put(4,"  APPLICATIONS","8") end
      for i,label in ipairs(apps) do
        local hot=desk.index==i
        local n=" "..i.." "
        local rhs=w>=36 and badges[i].."  " or ""
        put(base+(i-1)*stride,split(" "..n.."  "..label,rhs),hot and "f" or "0",hot and "9" or "d",
          {{2,3,hot and "0" or "9","b"},{w-#rhs+1,#rhs,hot and "f" or "8"}})
      end
      if h>=17 then
        local last
        for i=#history,1,-1 do if history[i].tag:find(" <%d+$") then last=history[i] break end end
        put(h-3,last and "  LAST RADIO  /  "..last.tag or "  WHITEOUT  /  FIELD TERMINAL","9")
        put(h-2,last and "  "..fit(last.text,w-3) or "  Station storage   /   Direct radio","8")
      end
      foot=w>=39 and " 1-5 Open    Arrows Move    Enter Select" or " 1-5 Open   Enter Select"
    elseif app=="exit" then
      header("EXIT")
      put(4,"  Stop POLARIS OS?","4")
      block(6,"Radio reception stops when you exit.")
      foot=" Enter Exit    Backspace Cancel"
    elseif app=="stations" then
      header("STATIONS")
      put(2," Heard on this channel","8","d")
      local peers=net.list(ch,false)
      if #peers==0 then block(5,"No stations heard yet. Check the channel and /silent settings in Radio.","8") end
      local cap=h-5
      local top=math.max(1,desk.station-cap+1)
      for i=top,math.min(#peers,top+cap-1) do
        local p=peers[i]
        selected(4+i-top,pad(p.name.." #"..p.id,math.max(10,w-15))..net.age(now()-p.at).." ago",i==desk.station)
      end
      foot=" Enter Ping    Backspace Desktop"
    elseif desk.form then
      local f=desk.form
      header(f.review and "REVIEW POST" or "NEW POST")
      put(2,"  "..(f.kind=="S" and "OFFER" or "WANTED")..(f.review and "   /   Public for 24h" or "   Tab switches type"),"4","d")
      local gap=h>=15 and 3 or 2
      local start=h>=15 and 4 or 3
      for i,label in ipairs(fields) do
        local active=not f.review and f.field==i
        put(start+(i-1)*gap,"  "..label,active and "9" or "8")
        local t=f[i]..(active and "_" or "")
        put(start+(i-1)*gap+1,"  "..t:sub(-math.max(1,w-3)),"0",active and "b" or "d")
      end
      if f.review and w<40 then
        for j=3,h-2 do data[j]=nil end
        block(3,f[2].." x "..f[1],"0")
        put(5,"  Terms","9")
        block(6,f[3],"4")
      elseif h>=16 then put(h-3,"  Physical handoff. No automatic payment.","8") end
      foot=f.review and " Enter Publish   Backspace Edit" or " Enter Next   Up/Down Edit   Del Cancel"
    elseif desk.detail and desk.stock[desk.detail] then
      local v=desk.stock[desk.detail]
      header(v.kind=="S" and "OFFER" or "WANTED")
      put(2,split("  "..v.name," #"..v.owner.." "),"9","d")
      block(4,v.qty.." x "..v.item,"0")
      put(6,"  TRADE TERMS","8")
      block(7,v.price,"4")
      if h>=14 then put(10,"  Expires in "..remaining(v),"8") end
      if v.owner==net.me then
        foot=desk.confirm and " Enter Confirm removal   Backspace Keep" or " Enter Withdraw    Backspace Listings"
      else
        foot=" Enter Public reply   Backspace Listings"
        if h>=16 then put(h-3,"  Confirm availability over radio.","8") end
      end
    else
      header("MARKETPLACE")
      local tabs=""
      for i,label in ipairs(filters) do tabs=tabs..(i==desk.filter and " ["..label.."]" or "  "..label.." ") end
      put(2,w>=36 and tabs or " < "..filters[desk.filter].." >","9","d")
      local items=list(desk.filter)
      desk.selected=math.max(1,math.min(desk.selected,#items))
      local cap=h>=15 and h-9 or h-6
      local top=math.max(1,desk.selected-cap+1)
      local n=w>=40 and w-30 or w-17
      put(4,"   TYPE    "..pad("ITEM",n).." QTY   "..(w>=40 and "STATION" or ""),"8")
      for i=top,math.min(#items,top+cap-1) do
        local v=items[i]
        selected(5+i-top,(v.kind=="S" and "Offer   " or "Wanted  ")..pad(v.item,n).." "..pad(tostring(v.qty),5).." "..(w>=40 and v.name or ""),i==desk.selected)
      end
      if h>=15 and #items>0 then
        local v=items[desk.selected]
        put(h-4,split("  "..v.name.."  #"..v.owner," "..remaining(v).." left "),"9","d")
        put(h-3,"  Terms   "..fit(v.price,w-11),"4","d")
      end
      if #items==0 then block(6,"No listings here. Press N to post or R to request a sync.","8") end
      foot=w>=45 and " N New   R Sync   <> Filter   Enter View   BS Back" or " N New  R Sync  <> Filter"
    end
    if desk.disk then put(h-1," Market storage error / check disk","e","d")
    elseif desk.notice~="" then put(h-1," "..desk.notice,"4","d")
    elseif app=="market" and not desk.form then put(h-1," Cached locally  /  24h expiry","8","d") end
    for y=1,h-1 do
      local d=data[y]
      if d then row(y,d[1],d[2],d[3],nil,nil,d[4]) else row(y,"") end
    end
    term.setCursorBlink(false)
    term.setCursorPos(1,h)
    if term.blit then term.blit(pad(foot,w),string.rep("0",w),string.rep("7",w)) else term.write(pad(foot,w)) end
  end
end


local function draw()
  local w,h = term.getSize()
  if w ~= width or h ~= height then cache,width,height = {},w,h end
  local dirty = false
  local function row(y,text,fg,bg,accent,span,runs)
    if y < 1 or y >= h then return end
    local line = (text .. string.rep(" ",w)):sub(1,w)
    fg,bg = fg or "0",bg or "f"
    local size = math.min(span or 0,w)
    local ink = string.rep(accent or fg,size) .. string.rep(fg,w-size)
    local paper=string.rep(bg,w)
    -- Each run is {first column, length, foreground, optional background}.
    for _,r in ipairs(runs or {}) do
      local a,b=math.max(1,r[1]),math.min(w,r[1]+r[2]-1)
      if a<=b then
        ink=ink:sub(1,a-1)..string.rep(r[3],b-a+1)..ink:sub(b+1)
        if r[4] then paper=paper:sub(1,a-1)..string.rep(r[4],b-a+1)..paper:sub(b+1) end
      end
    end
    local key = line .. ink .. paper
    if cache[y] == key then return end
    cache[y],dirty = key,true
    term.setCursorPos(1,y)
    if term.blit then term.blit(line,ink,paper) else term.write(line) end
  end
  local function split(left,right)
    local room = math.max(0,w-#right)
    return left:sub(1,room) .. string.rep(" ",math.max(0,room-#left)) .. right
  end
  if nav.boot then
    local mid=math.ceil(h/2)
    local len=math.max(1,math.min(w-4,30))
    local fill=math.floor(len*nav.boot/12)
    local function centered(t) return string.rep(" ",math.max(0,math.floor((w-#t)/2)))..t end
    for y=1,h-1 do
      if y==mid-3 then row(y,centered(({"+","x","*","+"})[nav.boot%4+1]),"6")
      elseif y==mid-2 then row(y,centered("P O L A R I S   O S"),"0")
      elseif y==mid-1 then row(y,centered("WHITEOUT   /   ARCTIC"),"3")
      elseif y==mid+1 then row(y,centered(string.rep("=",fill)..string.rep("-",len-fill)),"7","f","3",math.floor((w-len)/2)+fill)
      elseif y==mid+2 then row(y,centered(nav.boot<=4 and "Station #"..net.me or nav.boot<=8 and ("TX "..(ui.tx and "ready" or "check").."   "..ui.rx) or "Opening desktop"),"9")
      elseif y==h-1 then row(y,centered("Press any key to skip"),"8")
      else row(y,"") end
    end
    term.setCursorBlink(false)
    return
  end
  if prefs.os.app~="radio" and not prefs.open then return prefs.os.draw(w,h,row,split) end
  if nav.panel=="Reader" then return nav.render(w,h,row,split) end
  if nav.panel then
    row(1,split(" * POLARIS / "..nav.panel:upper()," [ Back ] "),"0","b")
    local themes=nav.panel=="Themes"
    row(2,split(" "..(themes and "Choose a color theme" or "Select an item"),nav.index.."/"..#nav.items.." "),"3","d")
    local step=themes and h>=18 and 2 or 1
    local capacity=math.max(1,math.floor((h-5)/step))
    local top=math.max(1,nav.index-capacity+1)
    for y=3,h-2 do
      local i=top+math.floor((y-3)/step)
      local item=nav.items[i]
      if item and (y-3)%step==0 and i<top+capacity then
        local selected=nav.index==i
        local right=themes and (opt.theme==item[2] and " ACTIVE " or " Apply ") or " > "
        row(y,split((selected and " > " or "   ")..item[1],right),"0",selected and "b" or "7",nil,nil,
          {{w-#right+1,#right,themes and opt.theme==item[2] and "5" or "0","d"}})
      else row(y,"") end
    end
    row(h-1," "..(themes and prefs.notice or "Up/Down  Enter select  Backspace return"),"9","d")
    term.setCursorBlink(false)
    term.setCursorPos(1,h)
    local foot=" [ Back ]   Arrows move   Enter selects"
    if term.blit then term.blit((foot..string.rep(" ",w)):sub(1,w),string.rep("0",w),string.rep("7",w))
    else term.write((foot..string.rep(" ",w)):sub(1,w)) end
    return
  end
  if prefs.open then
    local page=prefs.pages[prefs.page]
    row(1,split(" * POLARIS  /  SETTINGS"," [ Back ] "),"0","b")
    local tabs,runs="",{}
    for i,p in ipairs(prefs.pages) do
      local a=math.ceil((i-1)*w/3)+1
      local size=math.ceil(i*w/3)-a+1
      local title=w>=36 and p[1] or ({"Look","Chat","Radio"})[i]
      local gap=math.max(0,math.floor((size-#title)/2))
      tabs=tabs..(string.rep(" ",gap)..title..string.rep(" ",size)):sub(1,size)
      runs[i]={a,size,i==prefs.page and "0" or "8",i==prefs.page and "a" or "7"}
    end
    row(2,tabs,"0","7",nil,nil,runs)
    local occupied={}
    local start=h>=14 and 5 or 3
    local step=h>=22 and 2 or 1
    local capacity=math.min(7,math.max(1,math.floor((h-1-start)/step)+1))
    local top=math.max(1,prefs.index-capacity+1)
    for i=top,top+capacity-1 do
      local item=page[i+1]
      local y=start+(i-top)*step
      local active=i==prefs.index
      occupied[y]=true
      local v=" < "..opt[item[1]].." > "
      row(y,split((active and " > " or "   ")..item[2],v),"0",active and "b" or "d",nil,nil,
        {{w-#v+1,#v,active and "4" or "9"}})
    end
    if h>=14 then
      local item=page[prefs.index+1]
      occupied[3],occupied[h-2],occupied[h-1]=true,true,true
      row(3,split(" "..page[1]," "..prefs.index.." / 7 "),"3","f")
      row(h-2," /set "..item[1].." "..opt[item[1]],"9","f")
      row(h-1," "..(prefs.notice or "Changes save automatically."),"5","d")
      if h>=17 then
        occupied[h-4]=true
        row(h-4,"   Aa   Aa   Aa   Aa   Aa   Aa ","0","f",nil,nil,
          {{3,4,"0","b"},{8,4,"0","a"},{13,4,"0","2"},{18,4,"3","7"},{23,4,"5","7"},{28,4,"9","7"}})
      end
    elseif prefs.notice and h>=11 then occupied[h-1]=true row(h-1,prefs.notice,"5","d") end
    for y=3,h-1 do if not occupied[y] then row(y,"","0","f") end end
    term.setCursorBlink(false)
    term.setCursorPos(1,h)
    local hint=w>=44 and " Tab Page   Arrows Edit   Backspace Close" or "Tab Page  <> Edit  Back"
    if term.blit then term.blit((hint..string.rep(" ",w)):sub(1,w),string.rep("0",w),string.rep("7",w))
    else term.write((hint..string.rep(" ",w)):sub(1,w)) end
    return
  end

  local mode = sweep and (sweep.hold and "HOLD" or "SCAN") or "SIGNAL"
  local ch = ui.rxChannel or ui.txChannel
  local label = ""
  for _,key in ipairs(names()) do
    if presets[key] == ch then label = key break end
  end
  if emergency and ch == emergency then label = "EMERGENCY" end
  local channel = tostring(ch or "--")
  if txModem and rxModem and ui.txChannel ~= ui.rxChannel then
    channel = "T"..tostring(ui.txChannel).."/R"..tostring(ui.rxChannel).."!"
  end
  local tx = pulseTX and "TX >>" or ui.silent and "SILENT" or ui.tx and "TX OK" or "NO TX"
  local rx = pulseRX and "RX <<" or ui.rx
  local link=" "..tx.."   "..rx.." "
  local state=scroll>0 and "HISTORY" or sweep and mode or net.quiet and "SILENT" or "Ins Desk"
  local count=opt.presence=="on" and #net.list(ch,true) or 0
  local title=(w>=33 and " POLARIS    " or " ").."CH "..channel
  if prefs.watch.enabled and prefs.watch.last and not sweep and not net.quiet then state="MAIL" end
  if prefs.unread>0 then state=prefs.unread.." unread" end
  local right=(updateState=="NEW" and "Update!  " or "").." "..state.." "
  row(1,split(title..(label~="" and "  "..label or ""),right),"0","b",nil,nil,{
    {w-#right+1,#right,"0",opt.header=="solid" and "b" or "a"},
    {w>=33 and 13 or 2,3+#channel,channel:find("!") and "1" or "4"}})
  local details=opt.pins=="on" and ("Pins "..(ui.txPin or "-").."/"..(ui.rxPin or "-").." ") or ""
  if w>=40 and count>0 then details=count.." heard   "..details end
  if prefs.diskWarning then details="Chat unsaved " end
  row(2,split(link,details),"0","d",nil,nil,{
    {2,#tx,ui.tx and not ui.silent and "5" or "1"},
    {5+#tx,#rx,ui.rx=="RX OK" and "5" or "1"}})
  local meter=""
  local bars=0
  if lastRX and lastRX.channel==ui.rxChannel and type(lastRX.margin)=="number" then
    for _,threshold in ipairs({0,25,100,250,500}) do
      if lastRX.margin>=threshold then bars=bars+1 end
    end
    meter=(w>=38 and "MARGIN " or "")..metric(lastRX.margin).."b "
    if w>=38 and opt.meter=="bars" then meter=meter.."||||| " end
  end
  if opt.meter=="off" then meter="" end
  row(3,split(" "..displayName.."  #"..net.me..(w>=40 and "   Level "..tostring(ui.level or "-") or ""),meter),"8","d",prefs.ink[opt.self],
    math.min(#displayName+1,math.max(0,w-#meter)),w>=38 and opt.meter=="bars" and {{w-5,bars,"5"}} or nil)
  local lines = {}
  local previousTag,previousTime
  for _,entry in ipairs(history) do
    local tag=entry.tag
    local name,direction,n=tag:match("^(.-) ([<>])(%d+)$")
    if name and opt.channel=="auto" and not sweep and tonumber(n)==ch then tag=name.." "..direction end
    local prefix = entry.time.."  "..tag.."  "
    if w>=45 and name and #tag<=8 then prefix=entry.time.."  "..tag..string.rep(" ",10-#tag) end
    if w < #prefix+8 then prefix = entry.tag:sub(1,math.max(0,w-8)).." " end
    if w < 8 then prefix = "" end
    if name and opt.time=="off" and w>=12 then prefix=tag:sub(1,w-8).."  " end
    local text = entry.text
    local indent = w>=45 and name and string.rep(" ",#prefix) or w>=32 and "       " or "  "
    local chat=opt.layout=="grouped" and name and w>=38 and h>=15 and not sweep
    local header
    local badge,shade
    if entry.receipt and opt.badges=="on" then
      badge,shade=receipts.label(entry.receipt)
      if not chat then text="["..badge.."] "..text end
    end
    if chat then
      local ink=entry.color=="e" and "e" or direction==">" and prefs.ink[opt.self] or prefs.ink[opt.accent]
      local tile=direction==">" and "2" or "b"
      local nick=name..((opt.channel=="always" or tonumber(n)~=ch) and " #"..n or "")
      local face=opt.avatars=="on" and (" "..(name:upper().." "):sub(1,2).."  ") or " "
      local tail=(badge and badge.."  " or "")..(opt.time=="on" and entry.time.." " or "")
      local bands={{1,#face,ink,opt.avatars=="on" and tile or "7"},{#face+1,#nick,ink},
        {w-#tail+1,#tail,"8"}}
      if badge then bands[#bands+1]={w-#tail+1,#badge,shade} end
      header={split(face..nick,tail),"0",0,bands,nil,entry,"7"}
      if opt.group=="off" or badge or previousTag~=entry.tag or previousTime~=entry.time then lines[#lines+1]=header end
      prefix,indent="  ","  "
    elseif not name and not sweep then
      prefix=tag=="SYS" and " > " or " "..tag.."  "
      if #prefix+6>w then prefix=" " end
      indent=string.rep(" ",#prefix)
    end
    previousTag,previousTime=entry.tag,entry.time
    local firstLine=true
    repeat
      local room = math.max(1,w-#prefix)
      local len = room
      if #text > room then
        local gap = text:sub(1,room):match("^.*()%s")
        if gap and gap > room/2 then len = gap end
      end
      local runs
      if firstLine and prefix:sub(1,5)==entry.time then
        runs={{1,5,"8"},{8,#tag,entry.color=="8" and "4" or entry.color}}
      end
      if name and firstLine and not chat and entry.color~="e" then
        local start=prefix:sub(1,5)==entry.time and 8 or 1
        runs={{start,math.max(0,#prefix-start+1),direction==">" and prefs.ink[opt.self] or prefs.ink[opt.accent]}}
      end
      if chat then runs=nil end
      lines[#lines+1] = {prefix..text:sub(1,len),entry.color,#prefix,runs,header,entry}
      firstLine=false
      text = text:sub(len+1)
      prefix = w > 4 and indent or ""
    until #text == 0
  end
  local room = math.max(0,h-5)
  scroll = math.min(scroll,math.max(0,#lines-room))
  local first = math.max(1,#lines-scroll-room+1)
  for i=0,room-1 do
    local l = lines[first+i]
    if l then
      if i==0 and l[5] then
        local who=l[6].tag:match("^(.-) [<>]") or ""
        row(3,split(" "..who," continued "),"0","7")
      end
      row(4+i,l[1],l[2]=="e" and "e" or "0",l[7] or "f",l[2],l[3],l[4])
    else row(4+i,"") end
  end
  local footer,runs="",{}
  local labels=w>=45 and nav.tabs or w>=32 and {"Theme","Prefs","CH","Scan","Who","Menu"} or {"UI","Set","CH","RF","On","..."}
  for i,label in ipairs(labels) do
    if i==4 and sweep then label=w>=32 and "Stop" or "X" end
    local a=math.floor((i-1)*w/6)+1
    local size=math.floor(i*w/6)-a+1
    local gap=math.max(0,math.floor((size-#label)/2))
    footer=footer..(string.rep(" ",gap)..label..string.rep(" ",size)):sub(1,size)
    local hot=nav.focus==i
    runs[i]={a,size,hot and "f" or "0",hot and "4" or i%2==0 and "7" or "d"}
  end
  row(h-1,footer,"0","7",nil,nil,runs)
  if dirty then drawInput() term.setCursorBlink(not nav.focus and opt.blink=="on") end
end


-- MAIN EVENT LOOP
-- =========================================================

prefs.restore()
if not ui.tx or ui.rx~="RX OK" then prefs.outage=true end
add("Insert desktop   /mk market   Tab menus")
if not txModem and not rxModem then add("No modems. Check wiring, then /rescan.") end
if net.quiet then add("Silent. /silent off enables ping replies.","NET","3") end
if UPDATE_URL ~= "" then
  local note=checkUpdate()
  if updateState~="WAIT" then add(note) end
end
paintTheme(false)
if opt.boot=="on" and term.isColor and term.isColor() then
  nav.boot=1
  nav.timer=os.startTimer(0.1)
  term.setBackgroundColor(colors.black)
  term.clear()
end
draw()

if prefs.watch.enabled then prefs.watch.timer=os.startTimer(5) end
net.timer=os.startTimer(tonumber(opt.beacon)-5+net.me%6)
local scanTimer = os.startTimer(interval)
-- The editor always runs first. While a CC:CE call waits for a server
-- tick, parallel still delivers characters and radio events to this task.
local pending = {}
local function editor()
  while true do
    local event,a,b,c,d,e = os.pullEventRaw()
    if nav.boot and (event=="char" or event=="key" or event=="paste") then
      nav.boot=nil
      prefs.refresh(false)
      pending[#pending+1]={"term_resize"}

    end
    if event=="key" and a==keys.insert and not b then
      pending[#pending+1]={"desktop"}
    elseif prefs.os.app~="radio" and not prefs.open and (event=="key" or event=="char" or event=="paste") then
      pending[#pending+1]={"app",event,a,b}
    elseif (prefs.open or nav.panel or nav.focus) and (event=="char" or event=="paste" or event=="key") then
      if event=="key" then pending[#pending+1]={event,a,b,c,d,e} end
    elseif event == "char" or event == "paste" then
      cursor = nil
      input = input .. tostring(a):gsub("%c"," ")
      drawInput()
    elseif event == "key" and a == keys.backspace then
      cursor = nil
      input = input:sub(1,-2)
      drawInput()
    elseif event == "key" and (a == keys.up or a == keys.down) then
      if not cursor then draft, cursor = input, #recall+1 end
      cursor = math.max(1,math.min(#recall+1,cursor+(a==keys.up and -1 or 1)))
      input = recall[cursor] or draft
      drawInput()
    elseif event == "key" and (a == keys.enter or a == keys.numPadEnter) then
      if input ~= "" then
        local word=input:lower():match("^/(%S+)")
        word=aliases[word] or word
        if word and word~="aim" and word~="beam" and word~="mail" and input ~= recall[#recall] then
          recall[#recall+1] = input
          if #recall>32 then table.remove(recall,1) end
        end
        pending[#pending+1] = {"submit",input}
        cursor,draft,input = nil,"",""
        drawInput()
      end
    elseif event == "terminate" then
      return
    elseif event == "timer" or event == "cee_radio_message" or event == "cee_fabric_message" or event == "term_resize"
        or event == "http_success" or event == "http_failure" or (event == "key" and
        (a == keys.tab or a == keys.pageUp or a == keys.pageDown or a==keys.home or a==keys["end"])) then
      pending[#pending+1] = {event,a,b,c,d,e}
    end
  end
end

local function handle(event,a,b,c,d,e)
  local redraw = true

  if event=="desktop" then
    if prefs.os.form then prefs.os.notice="Del cancels your draft first."
    else prefs.os.open("home") end
  elseif event=="timer" and (a==prefs.os.timer or a==prefs.os.resend) then
    prefs.os.tick(a)
  elseif event=="app" then
    if prefs.os.app~="radio" and not prefs.open and not (a=="key" and c and (b==keys.enter or b==keys.numPadEnter)) then prefs.os.handle(a,b) end
  elseif prefs.open and event=="key" then
    prefs.handle(event,a)
  elseif (nav.panel or nav.focus) and event=="key" then
    nav.handle(event,a)
  elseif event=="key" and a==keys.home then
    prefs.latest()
  elseif event=="key" and a==keys["end"] then
    scroll,prefs.unread=0,0
  elseif event=="key" and a==keys.tab then
    nav.handle(event,a,b,c)
  elseif event=="timer" and nav.boot and a==nav.timer then
    if nav.boot>=12 then nav.boot=nil prefs.refresh(false)
    else nav.boot=nav.boot+1 nav.timer=os.startTimer(0.1) end
  elseif event=="timer" and a==prefs.watch.timer and prefs.watch.enabled then
    local w=prefs.watch
    w.timer=os.startTimer(60)
    if not waiting and not retry and not net.pending and not pairing and not sweep
      and (route=="wired" or not net.quiet) then
      mailbox("inbox","",true)
      w.status=waiting and "checking" or "transport unavailable"
    else w.status="paused" end
  elseif event=="timer" and a==net.timer then
    net.tick()
  elseif event=="timer" and net.pending and a==net.pending.timer then
    add("No reply from #"..net.pending.id,"NET","1")
    receipts.power(net.pending.ch,net.pending.id)
    net.pending=nil
  elseif event=="timer" and receipts.timeout(a) then
    redraw=true
  elseif event=="timer" and pairing and a==pairing.timer then
    beacon()
  elseif event=="cee_fabric_message" then
    if type(a)=="number" then coreResponse(b,a,nil,"wired")
    else coreResponse(a,b,nil,"wired") end
  elseif event=="timer" and waiting and a==waiting.timer then
    if waiting.auto then
      prefs.watch.status="no rack reply"
      waiting=nil
    else
      retry,waiting=waiting,nil
      add("CORE unconfirmed. /retry before another request.","MAIL","1")
    end
  elseif event == "timer" and sweep and a == sweep.timer then
    stepScan()
    ui = snapshot()
  elseif event == "timer" and a == pulseRX then
    pulseRX = nil
  elseif event == "timer" and a == pulseTX then
    pulseTX = nil
  elseif event == "timer" and a == scanTimer then
    discover()
    local fresh = snapshot()
    redraw = false
    for _, key in ipairs({"tx","level","silent","rx","txPin","rxPin","txChannel","rxChannel"}) do
      if fresh[key] ~= ui[key] then
        redraw = true
        record("HW",key.." "..tostring(ui[key]).." -> "..tostring(fresh[key]))
      end
    end
    if sweep and (rxPin ~= sweep.pin or fresh.rxChannel ~= sweep.channel or fresh.rx ~= "RX OK") then
      stopScan(false)
      redraw = true
    end
    local before=prefs.outage
    prefs.recover(fresh)
    if before~=prefs.outage then redraw=true end
    ui = fresh
    scanTimer = os.startTimer(interval)

  elseif event == "cee_radio_message" then
    local format = EVENT_FORMAT

    if type(a) == "number" and type(c) ~= "number" then
      format = "legacy"

    elseif type(a) ~= "number" and type(c) == "number" then
      format = "current"
    end

    if verbose then record("API","RX layout "..format.." | "..type(a).."/"..type(b).."/"..type(c)) end
    if format == "legacy" then
      receive(c, b, a, d, e)
    else
      receive(a, b, c, d, e)
    end

  elseif event == "http_success"
    and a == UPDATE_URL
    and UPDATE_URL ~= "" then

    local install = installRequested and updateState == "WAIT"
    installRequested = false
    local ok, body = pcall(b.readAll)
    if not ok then body = nil end
    b.close()

    local remote = readBuild(body)

    if not remote then
      updateState = "ERROR"
      add("Invalid update manifest.")

    elseif remote > BUILD then
      updateState = "NEW"
      if install then
        maintenance(function(path) return replaceProgram(path, body, false) end)
      elseif body:match("^%-%- POLARIS RADIO") then
        add("Build " .. remote .. " available. /update install")
      else
        add("Build " .. remote .. " available. Need full source to install.")
      end

    else
      updateState = "OK"
      if manualCheck then add("POLARIS is up to date.") end
    end

  elseif event == "http_failure"
    and a == UPDATE_URL
    and UPDATE_URL ~= "" then

    if c then
      c.close()
    end

    updateState = "ERROR"
    installRequested = false
    add("Update check failed.")

  elseif event == "submit" then
    scroll = 0
    command(a)
    if running and a:sub(1,1)=="/" then ui = snapshot() end

  elseif event == "key" then
    if a == keys.pageUp then
      scroll = scroll + tonumber(opt.scroll)

    elseif a == keys.pageDown then
      scroll = math.max(0, scroll - tonumber(opt.scroll))

    else
      redraw = false
    end

  elseif event ~= "term_resize" then
    redraw = false
  end

  if running and redraw then
    draw()
  end
end

-- =========================================================
local function radio()
  while running do
    if #pending == 0 then os.pullEventRaw() end
    while running and #pending > 0 do
      handle(table.unpack(table.remove(pending,1),1,6))
    end
  end
end

local okUI,uiError=pcall(parallel.waitForAny,editor,radio)
paintTheme(true)
if not okUI then error(uiError,0) end
if running then stopScan(true) end

-- SHUTDOWN
-- =========================================================

term.setCursorBlink(false)
term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)

print("POLARIS OS closed.")
-- END POLARIS
