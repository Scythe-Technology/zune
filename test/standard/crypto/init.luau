--!strict

local crypto = zune.crypto

local testing = require("@zune/testing")

local describe = testing.describe
local expect = testing.expect
local test = testing.test

describe("hash", function()
    test("hash", function()
        local hasher = crypto.createHash("sha1")
        hasher:update("test")
        expect(hasher:digest("base64")).toBe("qUqP5cyxm6YcTAhz05Hph5gvu9M=")
        hasher:update("test")
        expect(hasher:digest("hex")).toBe("a94a8fe5ccb19ba61c4c0873d391e987982fbbd3")
        hasher:update("test")
        expect(buffer.tostring(hasher:digest())).toBe(
            "\xA9J\x8F\xE5\xCC\xB1\x9B\xA6\x1CL\bs\xD3\x91\xE9\x87\x98/\xBB\xD3"
        )
        hasher:update("test")
        expect(buffer.tostring(hasher:digest("binary"))).toBe(
            "\xA9J\x8F\xE5\xCC\xB1\x9B\xA6\x1CL\bs\xD3\x91\xE9\x87\x98/\xBB\xD3"
        )

        expect(hasher:digest("base64")).toBe("2jmj7l5rSw0yVb/vlWAYkK/YBwk=")
        expect(hasher:digest("base64")).toBe("2jmj7l5rSw0yVb/vlWAYkK/YBwk=")

        hasher:update("test")
        local copy = hasher:copy()
        expect(copy:digest("base64")).toBe("qUqP5cyxm6YcTAhz05Hph5gvu9M=")
        expect(hasher:digest("base64")).toBe("qUqP5cyxm6YcTAhz05Hph5gvu9M=")
    end)

    test("hmac", function()
        local hasher = crypto.createHash("sha1", "ez secret")
        hasher:update("test")
        local copy = hasher:copy()
        expect(hasher:digest("base64")).toBe("dLxpVOlznkVJH7UJfDJ0Ms6wO+8=")
        expect(function()
            hasher:update("test")
        end).toThrow("hasher already used")
        expect(copy:digest("base64")).toBe("dLxpVOlznkVJH7UJfDJ0Ms6wO+8=")
        expect(function()
            copy:copy()
        end).toThrow("hasher already used")
    end)
    test("timingSafeEql", function()
        expect(crypto.timingSafeEql("secret", "secret")).toBe(true)
        expect(crypto.timingSafeEql(buffer.fromstring("secret"), "secret")).toBe(true)
        expect(crypto.timingSafeEql("secret", "secreT")).toBe(false)
        expect(crypto.timingSafeEql("short", "longer")).toBe(false)
        expect(crypto.timingSafeEql("", "")).toBe(true)
    end)

    test("ed25519", function()
        local seed = string.rep("\x42", 32)
        local kp = crypto.ed25519.generateKeyPair(seed)
        expect(buffer.len(kp.public_key)).toBe(32)
        expect(buffer.len(kp.secret_key)).toBe(64)

        local sig = crypto.ed25519.sign("hello world", kp.secret_key)
        expect(buffer.len(sig)).toBe(64)
        expect(crypto.ed25519.verify(sig, "hello world", kp.public_key)).toBe(true)
        expect(crypto.ed25519.verify(sig, "tampered", kp.public_key)).toBe(false)

        local sig_from_seed = crypto.ed25519.sign("hello world", seed)
        expect(buffer.tostring(sig_from_seed)).toBe(buffer.tostring(sig))

        local rnd = crypto.ed25519.generateKeyPair()
        local rnd_sig = crypto.ed25519.sign("msg", rnd.secret_key)
        expect(crypto.ed25519.verify(rnd_sig, "msg", rnd.public_key)).toBe(true)
        expect(crypto.ed25519.verify(rnd_sig, "msg", kp.public_key)).toBe(false)
        expect(crypto.ed25519.verify("short", "msg", rnd.public_key)).toBe(false)
    end)

    test("x25519", function()
        local alice = crypto.x25519.generateKeyPair()
        local bob = crypto.x25519.generateKeyPair()
        expect(buffer.len(alice.public_key)).toBe(32)
        expect(buffer.len(alice.secret_key)).toBe(32)
        expect(buffer.tostring(crypto.x25519.recoverPublicKey(alice.secret_key))).toBe(
            buffer.tostring(alice.public_key)
        )

        local shared_a = crypto.x25519.scalarmult(alice.secret_key, bob.public_key)
        local shared_b = crypto.x25519.scalarmult(bob.secret_key, alice.public_key)
        expect(buffer.len(shared_a)).toBe(32)
        expect(buffer.tostring(shared_a)).toBe(buffer.tostring(shared_b))
    end)

    test("hkdf", function()
        -- RFC 5869 Test Case 1 (SHA-256)
        local ikm = string.rep("\x0b", 22)
        local salt = "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c"
        local info = "\xf0\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9"
        local prk = crypto.hkdf.extract("sha256", salt, ikm)
        expect(buffer.len(prk)).toBe(32)
        local okm = crypto.hkdf.expand("sha256", prk, info, 42)
        expect(buffer.len(okm)).toBe(42)
        expect(buffer.tostring(okm)).toBe(
            "\x3c\xb2\x5f\x25\xfa\xac\xd5\x7a\x90\x43\x4f\x64\xd0\x36\x2f\x2a"
                .. "\x2d\x2d\x0a\x90\xcf\x1a\x5a\x4c\x5d\xb0\x2d\x56\xec\xc4\xc5\xbf"
                .. "\x34\x00\x72\x08\xd5\xb8\x87\x18\x58\x65"
        )

        local prk512 = crypto.hkdf.extract("sha512", salt, ikm)
        expect(buffer.len(prk512)).toBe(64)
        expect(buffer.len(crypto.hkdf.expand("sha512", prk512, info, 64))).toBe(64)
    end)

    test("tls memory and insecure client", function()
        local empty_bundle = crypto.tls.bundleFromMemory("")
        expect(empty_bundle).toBe(expect.type("userdata"))
        expect(function()
            crypto.tls.keyPairFromMemory("", "")
        end).toThrow()

        local client = crypto.tls.createClient({
            host = "localhost",
            insecure_skip_verify = true,
            alpn = { "h2", "http/1.1" },
        })
        expect(client.established).toBe(false)
        expect(client:alpn()).toBeNil()
        expect(function()
            crypto.tls.createClient({
                host = "localhost",
                insecure_skip_verify = true,
                alpn = { "" },
            })
        end).toThrow("alpn protocol length must be between 1 and 255 bytes")
    end)

    test("post-quantum kem", function()
        for _, algo in
            {
                crypto.kem.MlKem512,
                crypto.kem.MlKem768,
                crypto.kem.MlKem1024,
                crypto.kem.MlKem768X25519,
                crypto.kem.MlKem768P256,
                crypto.kem.MlKem1024P384,
            }
        do
            local kp = algo.generateKeyPair()
            local enc = algo.encapsulate(kp.public_key)
            local shared = algo.decapsulate(enc.ciphertext, kp.secret_key)
            expect(buffer.len(shared)).toBe(32)
            expect(buffer.tostring(shared)).toBe(buffer.tostring(enc.shared_secret))
        end

        local det_a = crypto.kem.MlKem768.generateKeyPair(string.rep("\x11", 64))
        local det_b = crypto.kem.MlKem768.generateKeyPair(string.rep("\x11", 64))
        expect(buffer.tostring(det_a.public_key)).toBe(buffer.tostring(det_b.public_key))

        local enc_a = crypto.kem.MlKem768.encapsulate(det_a.public_key, string.rep("\x22", 32))
        local enc_b = crypto.kem.MlKem768.encapsulate(det_a.public_key, string.rep("\x22", 32))
        expect(buffer.tostring(enc_a.shared_secret)).toBe(buffer.tostring(enc_b.shared_secret))
        expect(buffer.tostring(enc_a.ciphertext)).toBe(buffer.tostring(enc_b.ciphertext))

        local xw_a = crypto.kem.MlKem768X25519.generateKeyPair(string.rep("\x33", 32))
        local xw_b = crypto.kem.MlKem768X25519.generateKeyPair(string.rep("\x33", 32))
        expect(buffer.tostring(xw_a.public_key)).toBe(buffer.tostring(xw_b.public_key))
    end)

    test("post-quantum mldsa", function()
        for _, algo in
            {
                crypto.mldsa.MlDsa44,
                crypto.mldsa.MlDsa65,
                crypto.mldsa.MlDsa87,
            }
        do
            local kp = algo.generateKeyPair()
            local sig = algo.sign("post-quantum message", kp.secret_key)
            expect(algo.verify(sig, "post-quantum message", kp.public_key)).toBe(true)
            expect(algo.verify(sig, "tampered", kp.public_key)).toBe(false)
            expect(algo.verify("short", "post-quantum message", kp.public_key)).toBe(false)

            local sig_ctx = algo.sign("post-quantum message", kp.secret_key, "zune-ctx")
            expect(algo.verify(sig_ctx, "post-quantum message", kp.public_key, "zune-ctx")).toBe(true)
            expect(algo.verify(sig_ctx, "post-quantum message", kp.public_key, "other-ctx")).toBe(false)
            expect(algo.verify(sig_ctx, "post-quantum message", kp.public_key)).toBe(false)
        end

        local seed = string.rep("\x55", 32)
        local kp = crypto.mldsa.MlDsa65.generateKeyPair(seed)
        local sig = crypto.mldsa.MlDsa65.sign("from seed", seed)
        expect(crypto.mldsa.MlDsa65.verify(sig, "from seed", kp.public_key)).toBe(true)
    end)
end)

require("@self/hash.test")
require("@self/hmac.test")
require("@self/random.test")
require("@self/uuid.test")

describe("aead", function()
    require("@self/aead/aegis")
    require("@self/aead/aes_gcm")
    require("@self/aead/aes_ocb")
    require("@self/aead/chacha_poly")
    require("@self/aead/isap")
    require("@self/aead/salsa_poly")
end)

require("@self/password.test")
