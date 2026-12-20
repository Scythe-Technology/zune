--!strict
--- @description Evaluate lua/luau code snippet.
--- @description
--- @description   eval <luau>
--- @description

local io = zune.io
local mem = zune.mem
local luau = zune.luau
local task = zune.task
local config = zune.config
local process = zune.process

local ansi = require("@zune/ansi").auto()

local function fail(label: string, msg: string): never
    print(`{ansi.paint(ansi.red, label)}: {msg}`)
    return process.exit(1)
end

local source = process.args[2]
if not source then
    fail("usage", "eval <luau>")
    return
end

local cwd = io.cwd()
local ok, stat = pcall(cwd.statFile, cwd, "zune.toml", nil)
if ok and stat.kind == "file" then
    local ok_loaded, err = pcall(config.loadFromFile, cwd, "zune.toml")
    if not ok_loaded then
        print(`{ansi.paint(ansi.blue, "configuration warning:")} failed to load zune.toml: {err}`)
    end
end

if mem.startsWith(source, "#!") then
    local newline = mem.findScalar(source, 10) -- '\n'
    source = if newline then string.sub(source, newline + 1) else ""
end

local cfg = config.get()
local features = cfg.runtime.features :: { [string]: boolean }
local filtered_zune: { [string]: any }? = nil
for _, enabled in features do
    if not enabled then
        local copy: { [string]: any } = {}
        for key, value in zune :: { [string]: any } do
            if features[key] ~= false then
                copy[key] = value
            end
        end
        filtered_zune = table.freeze(copy)
        break
    end
end

_G._FILE = { main = true }
if filtered_zune then
    _G.zune = filtered_zune
end

local function syntax(message: unknown): never
    local text = tostring(message)
    if mem.startsWith(text, ":") then
        text = `///EVAL{text}`
    end
    return fail("syntax error", text)
end

local compiled, bytecode = pcall(function()
    return luau.compile(source, {
        coverage_level = cfg.runtime.luau.coverage_level,
    })
end)
if not compiled then
    syntax(bytecode)
    return
end

local loaded, chunk = pcall(function()
    return luau.load(bytecode, {
        chunk_name = "=///EVAL",
        native_code_gen = cfg.runtime.luau.default_ncg,
    })
end)
if not loaded then
    syntax(chunk)
end

task.spawn(function()
    chunk()
end)
