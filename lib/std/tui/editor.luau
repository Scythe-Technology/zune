--!strict
--!optimize 2

local mem = zune.mem

local fs = require("@zune/fs")
local io = require("@zune/io")
local ansi = require("@zune/ansi").auto()

local MAX_HISTORY = 200
local NON_LETTER = " `~!@#$%^&*()-_=+[]{}\\|;:'\",<.>/?"

local NEWLINE = 10 -- '\n'
local CARRIAGE_RETURN = 13 -- '\r'
local ESCAPE = 0x1B
local CSI = 91 -- '['
local TAB = 9 -- '\t'
local INTERRUPT = 3
local EOF_BYTE = 4
local CTRL_BACKSPACE = 23
local DELETE = 127
local IGNORED_CONTROL_MIN = 22
local IGNORED_CONTROL_MAX = 31

local PARAM = 49 -- '1'
local PARAM_SEP = 59 -- ';'
local CTRL_MODIFIER = 53 -- '5'
local OTHER_MODIFIER = {
    [50] = true, -- '2'
    [51] = true, -- '3'
    [52] = true, -- '4'
    [54] = true, -- '6'
}

local UP = 65 -- 'A'
local DOWN = 66 -- 'B'
local RIGHT = 67 -- 'C'
local LEFT = 68 -- 'D'

local out = io.createWriter(io.stdout)
local one = buffer.create(1)

local Editor = {} :: EditorImpl
Editor.__index = Editor

type EditorImpl = {
    __index: EditorImpl,
    create: (path: string?) -> Editor,
    read: (self: Editor, prompt: string) -> (string?, string?),
    close: (self: Editor) -> (),
}

export type Editor = setmetatable<{
    history: { string },
    history_path: string?,
}, EditorImpl>

local function readByte(): number?
    local n = io.stdin:read(one, 0, 1)
    if n == 0 then
        return nil
    end
    return buffer.readu8(one, 0)
end

local function blank(entry: string): boolean
    return string.match(entry, "^[ \r]*$") ~= nil
end

local function remember(history: { string }, entry: string)
    if string.match(entry, "^ *$") or history[#history] == entry then
        return
    end
    table.insert(history, entry)
    while #history > MAX_HISTORY do
        table.remove(history, 1)
    end
end

local function loadHistory(path: string): { string }
    local history = {}
    local ok, file = pcall(function(): File
        return io.cwd():openFile(path)
    end)
    if not ok then
        if (file :: any) == "FileNotFound" then
            return history
        end
        error(file, 0)
    end

    local reader = io.createPosReader(file)
    local text = buffer.tostring(reader:readRemainingAlloc())
    file:close()

    local start = 0
    while start < #text do
        local new_line = mem.findScalarPos(text, start, NEWLINE)
        local stop = if new_line then new_line else #text
        local entry = buffer.tostring(mem.slice(text, start, stop - start))
        if not blank(entry) then
            table.insert(history, entry)
        end
        if not new_line then
            break
        end
        start = new_line + 1
    end

    while #history > MAX_HISTORY do
        table.remove(history, 1)
    end

    return history
end

local function saveHistory(path: string, history: { string })
    local parent = fs.path.dirname(path)
    if parent then
        io.cwd():createDirPath(parent)
    end
    local file = io.cwd():createFile(path, {
        truncate = true,
        nonblocking = true,
    })
    local writer = io.createPosWriter(file)
    if #history > 0 then
        writer:writeAll(table.concat(history, "\n"))
        writer:writeAll("\n")
    end
    file:close()
end

function Editor.close(self: Editor)
    if self.history_path then
        saveHistory(self.history_path, self.history)
    end
end

local function wordRight(line: string, from: number): number
    local front = mem.findAnyPos(line, from, NON_LETTER)
    if not front then
        return #line
    end
    return mem.findNonePos(line, front, NON_LETTER) or #line
end

local function wordLeft(line: string, from: number): number
    local prefix = mem.slice(line, 0, from)
    local letter = mem.findNoneLast(prefix, NON_LETTER)
    if not letter then
        return 0
    end
    local sep = mem.findAnyLast(mem.slice(prefix, 0, letter), NON_LETTER)
    return if sep then sep + 1 else 0
end

local function readPiped(prompt: string): (string?, string?)
    out:writeAll(prompt)
    local chars = {}
    while true do
        local byte = readByte()
        if not byte then
            if #chars == 0 then
                return nil, "eof"
            end
            return table.concat(chars), nil
        end
        if byte == NEWLINE then
            out:writeAll("\n")
            return table.concat(chars), nil
        end
        if byte ~= CARRIAGE_RETURN then
            table.insert(chars, string.char(byte))
        end
    end
end

local function readCsi(): (number?, string, string?)
    if readByte() ~= CSI then
        return nil, "none", nil
    end
    local key = readByte()
    if not key then
        return nil, "none", "eof"
    end
    if key ~= PARAM then
        return key, "none", nil
    end
    if readByte() ~= PARAM_SEP then
        return nil, "none", nil
    end
    local modifier = readByte()
    local move = "none"
    if modifier == CTRL_MODIFIER then
        move = "ctrl"
    elseif modifier and OTHER_MODIFIER[modifier] then
        move = "other"
    else
        return nil, "none", nil
    end
    key = readByte()
    if not key then
        return nil, "none", "eof"
    end
    return key, move, nil
end

local function readTerminal(self: Editor, prompt: string): (string?, string?)
    if not io.terminal.enableRawMode() then
        return nil, "terminal"
    end

    local line = ""
    local cursor = 0
    local history = self.history
    local position = #history + 1
    local draft: string? = nil

    local function draw()
        local tail = #line - cursor
        local rest = if tail > 0 then ansi.cursorMove("left", tail) else ""
        out:writeAll(`{ansi.erase("entire_line")}\r{ansi.paint(ansi.green, prompt)}{line}{rest}`)
    end

    local function finish(value: string?, reason: string?): (string?, string?)
        io.terminal.restoreMode()
        out:writeAll("\n")
        return value, reason
    end

    local function recall(text: string)
        line = text
        cursor = #line
        draw()
    end

    local function older()
        if #history == 0 then
            return
        end
        if position > #history then
            draft = line
        end
        if position > 1 then
            position -= 1
        end
        local entry = history[position]
        if entry then
            recall(entry)
        end
    end

    local function newer()
        if position <= #history then
            position += 1
        end
        if position > #history then
            recall(draft or "")
            draft = nil
        else
            local entry = history[position]
            if entry then
                recall(entry)
            end
        end
    end

    draw()
    while true do
        local byte = readByte()
        if not byte then
            return finish(nil, "eof")
        end
        if byte == ESCAPE then
            local key, move, reason = readCsi()
            if reason == "eof" then
                return finish(nil, "eof")
            end
            if not key then
                continue
            end
            if key == UP then
                older()
            elseif key == DOWN then
                newer()
            elseif key == RIGHT then
                if move == "other" or cursor == #line then
                    continue
                end
                cursor = if move == "ctrl" then wordRight(line, cursor) else cursor + 1
                draw()
            elseif key == LEFT then
                if move == "other" or cursor == 0 then
                    continue
                end
                cursor = if move == "ctrl" then wordLeft(line, cursor) else cursor - 1
                draw()
            end
        elseif byte == NEWLINE or byte == CARRIAGE_RETURN then
            remember(history, line)
            return finish(line, nil)
        elseif byte == DELETE then
            if cursor == 0 then
                continue
            end
            line = `{line:sub(1, cursor - 1)}{line:sub(cursor + 1)}`
            cursor -= 1
            draw()
        elseif byte == CTRL_BACKSPACE then
            local next_cursor = wordLeft(line, cursor)
            if next_cursor == cursor then
                continue
            end
            line = `{line:sub(1, next_cursor)}{line:sub(cursor + 1)}`
            cursor = next_cursor
            draw()
        elseif byte == INTERRUPT or byte == EOF_BYTE then
            return finish(nil, if byte == INTERRUPT then "interrupt" else "eof")
        elseif byte >= IGNORED_CONTROL_MIN and byte <= IGNORED_CONTROL_MAX then
            continue
        else
            if byte == TAB then
                byte = string.byte(" ")
            end
            local char = string.char(byte)
            line = `{line:sub(1, cursor)}{char}{line:sub(cursor + 1)}`
            cursor += 1
            draw()
        end
    end
end

function Editor.read(self: Editor, prompt: string): (string?, string?)
    if io.terminal.isTty() then
        return readTerminal(self, prompt)
    end
    local value, reason = readPiped(prompt)
    if value then
        remember(self.history, value)
    end
    return value, reason
end

function Editor.create(path: string?): Editor
    return setmetatable({
        history = if path then loadHistory(path) else {},
        history_path = path,
    }, Editor)
end

return Editor
