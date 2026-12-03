-- Measure the settled SimpleUI Home process without opening any WeRead view.
-- The shell harness samples this live process after the READY line.
require("setupkoenv")
package.path = "spec/front/unit/?.lua;" .. package.path
require("commonrequire")

local home = assert(os.getenv("KO_HOME"))
local include_weread = os.getenv("WEREAD_MEMORY_INCLUDE_PLUGIN") ~= "0"

G_reader_settings:saveSetting("language", "zh_CN")
G_reader_settings:saveSetting("extra_plugin_paths", { home .. "/plugins" })
G_reader_settings:saveSetting("flash_ui", false)
require("gettext").changeLang("zh_CN")

local loader = require("pluginloader")
local enabled = { coverbrowser = true, simpleui = true, statistics = true }
if include_weread then enabled.weread = true end
local disabled = {}
for _, item in ipairs(loader:_discover()) do
    if not enabled[item.name] then disabled[item.name] = true end
end
G_reader_settings:saveSetting("plugins_disabled", disabled)
loader.enabled_plugins = nil
loader:loadPlugins()

local socket = require("socket")
local UIManager = require("ui/uimanager")
local FileManager = require("apps/filemanager/filemanager")
UIManager:setRunForeverMode()
UIManager:setInputTimeout(0)

local function spin(seconds)
    local deadline = socket.gettime() + seconds
    repeat
        UIManager:handleInput()
        socket.sleep(0.02)
    until socket.gettime() >= deadline
end

local function wait_for(label, predicate)
    local deadline = socket.gettime() + 15
    repeat
        UIManager:handleInput()
        if predicate() then return end
        socket.sleep(0.02)
    until socket.gettime() >= deadline
    error("timeout: " .. label)
end

FileManager:showFiles(home .. "/weread-mock/cache")
wait_for("FileManager plugins", function()
    local fm = FileManager.instance
    return fm and fm.simpleui and (not include_weread or fm.weread)
end)
FileManager.instance.simpleui:onSimpleUIGoHomescreen()
local Home = require("screens/sui_homescreen")
wait_for("SimpleUI Home", function() return Home.getInstance("hs") end)
spin(0.8)

-- Close one-time database conversion notices without exercising WeRead UI.
for _ = 1, 5 do
    local top = UIManager._window_stack[#UIManager._window_stack]
    top = top and top.widget
    if not top or top.name == "homescreen" then break end
    UIManager:close(top)
    spin(0.05)
end

local lua_raw_kb = collectgarbage("count")
collectgarbage("collect")
collectgarbage("collect")
local lua_gc_kb = collectgarbage("count")
local loaded, weread_loaded, ui_loaded = 0, 0, 0
local weread_modules = {}
for name in pairs(package.loaded) do
    loaded = loaded + 1
    if name:match("^weread[./]") or name:match("^integrations[./]") then
        weread_loaded = weread_loaded + 1
        weread_modules[#weread_modules + 1] = name
    end
    if name:match("^ui/") or name:match("^weread%.ui[./]") then
        ui_loaded = ui_loaded + 1
    end
end
table.sort(weread_modules)
local ffi = require("ffi")
ffi.cdef("int getpid(void);")
print(string.format(
    "READY pid=%d lua_raw_kb=%.1f lua_gc_kb=%.1f loaded=%d weread_loaded=%d ui_loaded=%d include_weread=%s",
    ffi.C.getpid(), lua_raw_kb, lua_gc_kb, loaded, weread_loaded, ui_loaded,
    tostring(include_weread)))
io.stdout:flush()
if os.getenv("WEREAD_MEMORY_DUMP_MODULES") == "1" then
    print("MODULES " .. table.concat(weread_modules, ","))
    io.stdout:flush()
end

spin(25)
UIManager:quit()
