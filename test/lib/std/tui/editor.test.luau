--!strict

local fs = require("@zune/fs")
local testing = require("@zune/testing")
local Editor = require("@zune/tui/editor")

local describe = testing.describe
local expect = testing.expect
local test = testing.test

local TEMP_DIR = zune.process.env.TEMP_PATH or error("TEMP_PATH environment variable is not set")

local function saved(path: string): string
    local editor = Editor.create(path)
    editor:close()
    return fs.readFile(path)
end

describe("editor", function()
    test("blank", function()
        local path = fs.path.join(TEMP_DIR, "editor-history")
        fs.writeFile(path, "alpha\n\nbeta\n  \n\r\nhello\r\ngamma")
        expect(saved(path)).toBe("alpha\nbeta\nhello\r\ngamma\n")
    end)

    test("limit", function()
        local path = fs.path.join(TEMP_DIR, "editor-history-long")
        local lines = {}
        for index = 1, 205 do
            lines[index] = tostring(index)
        end
        fs.writeFile(path, table.concat(lines, "\n"))
        local editor = Editor.create(path)
        expect(#editor.history).toBe(200)
        expect(editor.history[1]).toBe("6")
        expect(editor.history[200]).toBe("205")
        editor:close()
    end)

    test("missing", function()
        local path = fs.path.join(TEMP_DIR, "editor-new/history")
        local editor = Editor.create(path)
        expect(#editor.history).toBe(0)
        editor:close()
        expect(fs.readFile(path)).toBe("")
    end)

    test("no path", function()
        Editor.create(nil):close()
    end)
end)

return nil
