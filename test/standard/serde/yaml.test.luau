--!strict
local serde = zune.serde

local testing = require("@zune/testing")

local describe = testing.describe
local expect = testing.expect
local test = testing.test

describe("yaml", function()
    describe("encoding", function()
        test("boolean", function()
            expect(serde.yaml.encode(true)).toBe("true")
            expect(serde.yaml.encode(false)).toBe("false")
        end)
        test("number", function()
            expect(serde.yaml.encode(123)).toBe("123")
            expect(serde.yaml.encode(123.123)).toBe("123.123")
        end)
        test("string", function()
            expect(serde.yaml.encode("foo bar")).toBe(`"foo bar"`)
            expect(serde.yaml.encode("foobar")).toBe(`"foobar"`)
        end)
        test("map", function()
            expect(serde.yaml.encode({ a = 1, b = 2, c = 3 })).toBe("a: 1\nc: 3\nb: 2")
            expect(serde.yaml.encode({ a = { b = { c = 3 } } })).toBe("a: \n    b: \n        c: 3")
            expect(serde.yaml.encode({ a = { b = {} } })).toBe("a: \n    b: \n")
            expect(serde.yaml.encode({ a = 1, b = 2, c = 3 }, { base_indent = 0 })).toBe("a: 1\nc: 3\nb: 2")
            expect(serde.yaml.encode({ a = 1, b = 2, c = 3 }, { base_indent = 2 })).toBe("  a: 1\n  c: 3\n  b: 2")
            expect(serde.yaml.encode({ a = { b = 1 } }, { base_indent = 2 })).toBe("  a: \n      b: 1")
            expect(function()
                serde.yaml.encode({ a = 1 }, { base_indent = -1 })
            end).toThrow("unsupported base indent -1")
        end)
    end)

    describe("decoding", function()
        test("number", function()
            expect(serde.yaml.decode("123")).toBe("123")
            expect(serde.yaml.decode("123.123")).toBe("123.123")
        end)
        test("string", function()
            expect(serde.yaml.decode("foo bar")).toBe("foo bar")
        end)
        test("slice", function()
            expect(serde.yaml.decode(buffer.fromstring("xxa: 1yy"), 2, 4)).toBe(expect.similar({
                a = "1",
            }))
        end)
        test("map", function()
            expect(serde.yaml.decode("a: 1\nb: 2\nc: 3")).toBe(expect.similar({
                a = "1",
                b = "2",
                c = "3",
            }))
            expect(serde.yaml.decode("a:\n  b:\n    c: 3")).toBe(expect.similar({
                a = {
                    b = {
                        c = "3",
                    },
                },
            }))
            expect(serde.yaml.decode("a:\n  b: []")).toBe(expect.similar({
                a = {
                    b = {},
                },
            }))
        end)
        test("list", function()
            expect(serde.yaml.decode("a: [1,2,3]")).toBe(expect.similar({
                a = { "1", "2", "3" },
            }))
            expect(serde.yaml.decode('a: ["foo"]')).toBe(expect.similar({
                a = { "foo" },
            }))
            expect(serde.yaml.decode("a:\n  b: []")).toBe(expect.similar({
                a = {
                    b = {},
                },
            }))
        end)
    end)

    describe("full", function()
        local full_table = {}
        full_table["a"] = "a"
        full_table["b"] = "100.20"
        full_table["e"] = { "1", "2", "3" }
        full_table["f"] = { a = "a", b = "100.20" }
        -- TODO: support encoded strings
        -- full_table["some_encoded_name"] = "someencoded\0value\1\n\n";
        full_table["g"] = table.clone(full_table)
        full_table["g"]["__sub"] = table.clone(full_table)
        full_table["h"] = table.clone(full_table)

        -- fixes
        full_table["g"]["__sub"]["g"] = nil :: any -- circular reference
        full_table["h"]["__sub"] = nil :: any -- circular reference
        full_table["h"]["g"] = nil :: any -- circular reference

        test("encode/decode", function()
            expect(serde.yaml.decode(serde.yaml.encode(full_table :: any))).toBe(expect.similar(full_table))
        end)
    end)
end)

return nil
