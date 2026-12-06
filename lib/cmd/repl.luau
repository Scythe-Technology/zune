--!strict
--- @description Start REPL session.

local process = zune.process

local fs = require("@zune/fs")
local io = require("@zune/io")
local ansi = require("@zune/ansi").auto()
local Editor = require("@zune/tui/editor")

local out = io.createWriter(io.stdout)
local env = getfenv()
local exit_armed = false
local finished = false

local home = process.env.HOME or process.env.USERPROFILE
local history_path = if type(home) == "string" and home ~= "" then fs.path.join(home, ".zune", ".history") else nil
local editor = Editor.create(history_path)

local function finish()
    if finished then
        return
    end
    finished = true
    local saved, save_err = pcall(function()
        editor:close()
    end)
    if not saved then
        out:writeAll(`{ansi.paint(ansi.yellow, "history")} {tostring(save_err)}\n`)
    end
    pcall(io.terminal.restoreMode)
end

local function call(fn: () -> ()): ...any
    local this = coroutine.running()

    local done = false
    local result: { [number]: any, n: number }

    zune.task.spawn(function()
        result = table.pack(pcall(fn))
        done = true
        if coroutine.status(this) == "suspended" then
            zune.task.spawn(this)
        end
    end)

    if not done then
        coroutine.yield()
    end

    if not result[1] then
        error(result[2], 0)
    end

    return table.unpack(result, 2, result.n)
end

local function run(source: string)
    local compiled, bytecode = pcall(zune.luau.compile, source, nil)
    if not compiled then
        out:writeAll(`{ansi.paint(ansi.red, "syntax")} {tostring(bytecode)}\n`)
        return
    end
    local loaded, fn = pcall(
        zune.luau.load,
        bytecode,
        {
            chunk_name = "REPL",
            env = env,
        } :: any
    )
    if not loaded then
        out:writeAll(`{ansi.paint(ansi.red, "syntax")} {tostring(fn)}\n`)
        return
    end
    local packed = table.pack(pcall(call, fn))
    if not packed[1] then
        out:writeAll(`{ansi.paint(ansi.red, "error")} {tostring(packed[2])}\n`)
    elseif packed.n > 1 then
        out:writeAll(`{zune.fmt.format(table.unpack(packed, 2, packed.n))}\n`)
    end
end

local function interrupt()
    if exit_armed then
        out:writeAll("\n")
        finish()
        process.exit(0)
    end
    exit_armed = true
    out:writeAll(`{ansi.paint(ansi.yellow, "^C")} again to exit.\n`)
end

local version = if type(_VERSION) == "string" then _VERSION else "unknown zune version"
out:writeAll(`{ansi.paint(ansi.bold, version)}\n{ansi.paint(ansi.dim, "ctrl-c twice to exit")}\n`)

process.onSignal("INT", interrupt)

local function loop()
    while true do
        local source, reason = editor:read("› ")
        if not source then
            if reason == "interrupt" then
                interrupt()
                continue
            end
            if reason == "terminal" then
                error("failed to enable raw mode", 0)
            end
            return
        end
        exit_armed = false
        run(source)
    end
end

local ok, err = pcall(loop)
finish()
if not ok then
    error(tostring(err), 0)
end
