--!strict
local serde = zune.serde

local testing = require("@zune/testing")

local describe = testing.describe
local expect = testing.expect
local test = testing.test

describe("json", function()
    describe("encoding", function()
        test("number", function()
            expect(serde.json.encode(1)).toBe("1")
            expect(serde.json.encode(1.123)).toBe("1.123")
            expect(function()
                serde.json.encode(0 / 0)
            end).toThrow(`invalid number value (cannot be inf or nan)`)
            expect(function()
                serde.json.encode(math.huge)
            end).toThrow(`invalid number value (cannot be inf or nan)`)
            expect(function()
                serde.json.encode(-math.huge)
            end).toThrow(`invalid number value (cannot be inf or nan)`)
        end)
        test("boolean", function()
            expect(serde.json.encode(true)).toBe("true")
            expect(serde.json.encode(false)).toBe("false")
        end)
        test("string", function()
            expect(serde.json.encode("test")).toBe(`"test"`)
            expect(serde.json.encode('te"st')).toBe(`"te\\"st"`)
            expect(serde.json.encode("te\\st")).toBe(`"te\\\\st"`)
            expect(serde.json.encode("te\nst")).toBe(`"te\\nst"`)
            expect(serde.json.encode("te\rst")).toBe(`"te\\rst"`)
            expect(serde.json.encode("te\tst")).toBe(`"te\\tst"`)
            expect(serde.json.encode("te\bst")).toBe(`"te\\bst"`)
            expect(serde.json.encode("te\fst")).toBe(`"te\\fst"`)
            expect(serde.json.encode("te\1st")).toBe(`"te\\u0001st"`)
            expect(serde.json.encode("\0\32\0")).toBe(`"\\u0000 \\u0000"`)
        end)
        test("null", function()
            expect(serde.json.encode(nil)).toBe("null")
            expect(serde.json.encode(serde.json.null)).toBe("null")
        end)
        test("object/array", function()
            expect(serde.json.encode({})).toBe("[]")
            expect(serde.json.encode({ a = 1, b = 2, c = 3 })).toBe(`\{"a":1,"c":3,"b":2\}`)
            expect(serde.json.encode({ a = { b = 2, c = 3, d = 4 } })).toBe(`\{"a":\{"d":4,"c":3,"b":2\}\}`)
            expect(serde.json.encode({ a = 1, b = serde.json.null, c = 3 })).toBe(`\{"a":1,"c":3,"b":null\}`)
            expect(serde.json.encode({ 1, 2, 3 })).toBe(`[1,2,3]`)

            expect(serde.json.encode({ 1, 2, 3 }, {
                pretty_indent = 0,
            })).toBe(`[1,2,3]`)

            expect(serde.json.encode({ 1, 2, 3 }, {
                pretty_indent = 1,
            })).toBe(`[\n  1,\n  2,\n  3\n]`)
            expect(serde.json.encode({ a = 1, b = 2, c = 3 }, {
                pretty_indent = 1,
            })).toBe(`\{\n  "a": 1,\n  "c": 3,\n  "b": 2\n\}`)
            expect(serde.json.encode({ a = 1, b = 2, c = 3 }, {
                pretty_indent = 2,
            })).toBe(`\{\n    "a": 1,\n    "c": 3,\n    "b": 2\n\}`)
            expect(serde.json.encode({ a = 1, b = 2, c = 3 }, {
                pretty_indent = 3,
            })).toBe(`\{\n\t"a": 1,\n\t"c": 3,\n\t"b": 2\n\}`)

            expect(serde.json.encode({ 1, 2, 3 }, {
                pretty_indent = 0,
                base_indent = 4,
            })).toBe(`[1,2,3]`)
            expect(serde.json.encode({ a = 1 }, {
                pretty_indent = 1,
                base_indent = 1,
            })).toBe(`\{\n    "a": 1\n  \}`)
        end)
        test("sort", function()
            local value = { a = 1, b = 2, c = 3 }
            expect(serde.json.encode(value, { sort = false })).toBe(serde.json.encode(value))
            expect(serde.json.encode(value, { sort = true })).toBe(`\{"a":1,"b":2,"c":3\}`)
            expect(serde.json.encode(value, {
                sort = true,
                pretty_indent = 1,
            })).toBe(`\{\n  "a": 1,\n  "b": 2,\n  "c": 3\n\}`)
            expect(serde.json.encode({ z = { b = 1, a = 2 }, a = 1 }, { sort = true })).toBe(
                `\{"a":1,"z":\{"a":2,"b":1\}\}`
            )
            expect(serde.json.encode({ { b = 1, a = 2 } }, { sort = true })).toBe(`[\{"a":2,"b":1\}]`)
            expect(serde.json.encode({ 3, 1, 2 }, { sort = true })).toBe(`[3,1,2]`)
            expect(serde.json.encode({}, { sort = true })).toBe(`[]`)
            expect(function()
                serde.json.encode({}, { sort = 1 :: any })
            end).toThrow("invalid value (boolean expected, got number)")
        end)
        test("fail", function()
            expect(function()
                serde.json.encode(function() end)
            end).toThrow(`unsupported value type (got function)`)
            expect(function()
                serde.json.encode(coroutine.create(function() end))
            end).toThrow(`unsupported value type (got thread)`)
            -- TODO: Remove this when buffer is supported
            expect(function()
                serde.json.encode(buffer.create(12))
            end).toThrow(`unsupported value type (got buffer)`)

            expect(function()
                serde.json.encode({ [function() end] = 1 })
            end).toThrow(`invalid key type (expected string, got function)`)
            expect(function()
                serde.json.encode({}, { pretty_indent = 4 })
            end).toThrow(`unsupported indent kind 4`)
            expect(function()
                serde.json.encode({}, { base_indent = -1 })
            end).toThrow("unsupported base indent -1")
        end)
    end)

    describe("decoding", function()
        test("number", function()
            expect(serde.json.decode("1")).toBe(1)
            expect(serde.json.decode("1.123")).toBe(1.123)
            expect(serde.json.decode("1.123e2")).toBe(1.123e2)
            expect(serde.json.decode("1.123e-2")).toBe(1.123e-2)
            expect(serde.json.decode("1.123e+2")).toBe(1.123e+2)
            expect(serde.json.decode("-1.123e2")).toBe(-1.123e2)
            expect(serde.json.decode("-1.123e-2")).toBe(-1.123e-2)
            expect(serde.json.decode("-1.123e+2")).toBe(-1.123e+2)
            expect(serde.json.decode("0")).toBe(0)
            expect(serde.json.decode("0.0")).toBe(0)
            expect(serde.json.decode("0.000")).toBe(0)
            expect(serde.json.decode("0.000e2")).toBe(0)
            expect(serde.json.decode("0.000e-2")).toBe(0)
            expect(serde.json.decode("0.000e+2")).toBe(0)
        end)
        test("boolean", function()
            expect(serde.json.decode("true")).toBe(true)
            expect(serde.json.decode("false")).toBe(false)
        end)
        test("string", function()
            expect(serde.json.decode(`""`)).toBe("")
            expect(serde.json.decode(`"t"`)).toBe("t")
            expect(serde.json.decode(`"te"`)).toBe("te")
            expect(serde.json.decode(`"te\\u0020"`)).toBe("te ")
            expect(serde.json.decode(`"te\\r"    `)).toBe("te\r")
            expect(serde.json.decode(`"test"`)).toBe("test")
            expect(serde.json.decode(`"\\u0000 \\u0000"`)).toBe("\0\32\0")
        end)
        test("null", function()
            expect(serde.json.decode("null")).toBe(nil)
            expect(serde.json.decode("[null]")).toBe(expect.similar({}))
            expect(serde.json.decode("null", nil, nil, {
                preserve_null = true,
            })).toBe(serde.json.null)
            expect(serde.json.decode("[null]", nil, nil, {
                preserve_null = true,
            })).toBe(expect.similar({ serde.json.null }))
        end)
        test("object/array", function()
            expect(serde.json.decode(`\{\}`)).toBe(expect.similar({}))
            expect(serde.json.decode(`\{"a":1,"b":2,"c":3\}`)).toBe(expect.similar({ a = 1, b = 2, c = 3 }))
            expect(serde.json.decode(`[]`)).toBe(expect.similar({}))
            expect(serde.json.decode(`[1, 2, 3]`)).toBe(expect.similar({ 1, 2, 3 }))
            expect(serde.json.decode(`\{ "a" :1 , "b"   : 2,       "c"   :    3       \}`)).toBe(
                expect.similar({ a = 1, b = 2, c = 3 })
            )
        end)
        test("slice", function()
            expect(serde.json.decode(buffer.fromstring("xx[1]yy"), 2, 3)).toBe(expect.similar({ 1 }))
        end)
        test("fail", function()
            expect(function()
                serde.json.decode("test")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode(`"test\\`)
            end).toThrow(`ParseStringError`)
            expect(function()
                serde.json.decode(`"test\\"`)
            end).toThrow(`ParseStringError`)
            expect(function()
                serde.json.decode("tru")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode("fals")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode("nul")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode("truex")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode("falsx")
            end).toThrow(`ParseValueError`)
            expect(function()
                serde.json.decode(`\{`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,"b":2`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,"b":2,`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,"b":2,"c":3`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,"b":2,"c":3,`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{"a":1,"b":2"c":3}`)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.decode(`\{ "a" :1 , "b"   : 2,       "c"   :    3       `)
            end).toThrow(`UnexpectedTokenError`)
            expect(function()
                serde.json.null.a = 2
            end).toThrow(`attempt to modify a readonly table`)
        end)
    end)

    describe("full", function()
        local full_table = {}
        full_table["a"] = "a"
        full_table["b"] = 100.20
        full_table["c"] = true
        full_table["d"] = serde.json.null
        full_table["e"] = { 1, 2, 3 }
        full_table["f"] = { a = "a", b = 100.20, c = true, d = serde.json.null }
        full_table["some encoded\0name"] = "someencoded\0value\1\n\n"
        full_table["g"] = table.clone(full_table)
        full_table["g"]["__sub"] = table.clone(full_table)
        full_table["h"] = table.clone(full_table)

        -- fixes
        full_table["g"]["__sub"]["g"] = nil :: any -- circular reference
        full_table["h"]["__sub"] = nil :: any -- circular reference
        full_table["h"]["g"] = nil :: any -- circular reference

        test("encode/decode", function()
            expect(serde.json.decode(serde.json.encode(full_table), nil, nil, { preserve_null = true })).toBe(
                expect.similar(full_table)
            )
        end)
    end)
end)

return nil
