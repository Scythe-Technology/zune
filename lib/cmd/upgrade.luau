--!strict
--- @description Upgrade the managed zune installation.
--- @description
--- @description   upgrade
--- @description   upgrade --canary
--- @description   upgrade --stable
--- @description   upgrade --revert

local mem = zune.mem
local ascii = zune.ascii
local process = zune.process

local fs = require("@zune/fs")
local io = require("@zune/io")
local zip = require("@zune/archive/zip")
local uri = require("@zune/net/uri")
local client = require("@zune/net/http/client")

local SemanticVersion = require("@zune/SemanticVersion")

local ansi = require("@zune/ansi").auto()

local IS_WINDOWS = zune.platform.os == "windows"
local BIN = if IS_WINDOWS then "zune.exe" else "zune"

local REPO_API = "https://api.github.com/repos/Scythe-Technology/zune/releases?per_page=20"
local LIST_LIMIT = 4 * 1024 * 1024
local ZIP_LIMIT = 64 * 1024 * 1024
local REDIRECT_LIMIT = 5
local EXEC_MODE = 493 -- 0755

local USAGE = `upgrade [--canary | --stable | --revert]`

local ALLOWED_HOSTS: { [string]: boolean } = {
    ["api.github.com"] = true,
    ["github.com"] = true,
    ["objects.githubusercontent.com"] = true,
    ["release-assets.githubusercontent.com"] = true,
    ["codeload.github.com"] = true,
}

export type Channel = "auto" | "stable" | "canary"
export type Status = "upgrade" | "already" | "none"

export type Build = {
    name: string,
    version: SemanticVersion.Version,
    prerelease: boolean,
}

export type Release = {
    name: string,
    version: SemanticVersion.Version,
    prerelease: boolean,
    published_at: string,
    has_asset: boolean,
    url: string?,
    digest: string?,
}

local upgrade = {}

local function fail(label: string, text: string): never
    print(`{ansi.paint(ansi.red, label)}: {text}`)
    return process.exit(1)
end

local function coreSign(left: SemanticVersion.Version, right: SemanticVersion.Version): number
    if left.major ~= right.major then
        return if left.major < right.major then -1 else 1
    end
    if left.minor ~= right.minor then
        return if left.minor < right.minor then -1 else 1
    end
    if left.patch ~= right.patch then
        return if left.patch < right.patch then -1 else 1
    end
    return 0
end

local function meetsMinimum(version: SemanticVersion.Version): boolean
    return version.major > 0 or (version.major == 0 and version.minor >= 6)
end

function upgrade.runtimeDir(home: string): string
    return fs.path.join(home, ".zune", "runtime")
end

function upgrade.backupPath(runtime_dir: string): string
    local parent = fs.path.dirname(runtime_dir) or error("bad runtime path", 0)
    return fs.path.join(parent, ".runtime.bak")
end

local function canonical(path: string): string
    local ok, real = pcall(fs.realPathFileAlloc, io.cwd(), path)
    local out = if ok then real else fs.path.resolve(path)
    if IS_WINDOWS then
        return (string.gsub(out, "/", "\\")):lower()
    end
    return out
end

function upgrade.isManagedInstall(exe_path: string, home: string): boolean
    local expected = fs.path.join(upgrade.runtimeDir(home), BIN)
    if fs.stat(expected).kind == "none" then
        return false
    end
    return canonical(exe_path) == canonical(expected)
end

function upgrade.assetName(os: string, arch: string, abi: string): string
    return `zune-{os}-{arch}-{abi}.zip`
end

function upgrade.entryPath(name: string): string?
    local path = string.gsub(name, "\\", "/")
    while mem.startsWith(path, "./") do
        path = string.sub(path, 3)
    end
    if path == "." or string.byte(path, 1) == 47 or string.match(path, "^%a:") then -- '/'
        return nil
    end
    local parts: { string } = {}
    local directory = string.byte(path, -1) == 47 -- '/'
    for _, part in string.split(path, "/") do
        if part == ".." then
            return nil
        end
        if part ~= "." and part ~= "" then
            table.insert(parts, part)
        end
    end
    if #parts == 0 then
        return nil
    end
    local joined = table.concat(parts, "/")
    return if directory then `{joined}/` else joined
end

local function parseVersion(raw: any): (string?, SemanticVersion.Version?)
    if type(raw) ~= "string" or raw == "" then
        return nil, nil
    end
    local text = raw
    if string.byte(text, 1) == 118 then -- 'v'
        local rest = string.sub(text, 2)
        if SemanticVersion.parse(rest) then
            text = rest
        end
    end
    local version = SemanticVersion.parse(text)
    if not version or not string.match(text, "^[%w%.%-%+]+$") or string.find(text, "..", 1, true) then
        return nil, nil
    end
    return text, version
end

function upgrade.parseReleases(body: string, asset: string): { Release }
    local ok, decoded = pcall(zune.serde.json.decode, body, nil, nil, nil)
    if not ok or type(decoded) ~= "table" or (#decoded == 0 and next(decoded)) then
        error("release list failed", 0)
    end

    local releases: { Release } = {}
    for _, item in decoded :: { any } do
        if type(item) ~= "table" or item.draft == true then
            continue
        end
        local label = if type(item.name) == "string" and item.name ~= "" then item.name else item.tag_name
        local text, version = parseVersion(label)
        if not text or not version then
            continue
        end

        local url: string? = nil
        local digest: string? = nil
        if type(item.assets) == "table" then
            for _, entry in item.assets :: { any } do
                if type(entry) ~= "table" or entry.name ~= asset then
                    continue
                end
                local download = entry.browser_download_url
                if type(download) ~= "string" or download == "" then
                    continue
                end
                url = download
                digest = if type(entry.digest) == "string" then entry.digest else nil
                break
            end
        end

        table.insert(releases, {
            name = text,
            version = version,
            prerelease = item.prerelease == true,
            published_at = if type(item.published_at) == "string" then item.published_at else "",
            has_asset = url ~= nil,
            url = url,
            digest = digest,
        })
    end
    return releases
end

local function newer(left: Release, right: Release, current_name: string): boolean
    local order = coreSign(left.version, right.version)
    if order ~= 0 then
        return order > 0
    end
    if left.published_at ~= right.published_at then
        return left.published_at > right.published_at
    end
    return left.name == current_name and right.name ~= current_name
end

local function pickChannel(want_pre: boolean, current: Build, releases: { Release }): (Release?, Status)
    local current_published: string? = nil
    for _, release in releases do
        if release.name == current.name then
            current_published = release.published_at
            break
        end
    end

    local best: Release? = nil
    for _, release in releases do
        if not release.has_asset or not meetsMinimum(release.version) or release.prerelease ~= want_pre then
            continue
        end
        local order = coreSign(release.version, current.version)
        local eligible = false
        if not current.prerelease then
            eligible = order > 0 or (not want_pre and release.name == current.name)
        elseif not want_pre then
            eligible = order >= 0
        elseif order > 0 then
            eligible = true
        elseif order == 0 then
            eligible = not current_published or release.name == current.name or release.published_at > current_published
        end
        if eligible and (not best or newer(release, best, current.name)) then
            best = release
        end
    end

    if not best then
        return nil, "none"
    end
    if best.name == current.name then
        return nil, "already"
    end
    return best, "upgrade"
end

function upgrade.pick(mode: Channel, current: Build, releases: { Release }): (Release?, Status)
    if mode == "canary" then
        return pickChannel(true, current, releases)
    end
    if mode == "stable" then
        return pickChannel(false, current, releases)
    end
    local stable, stable_status = pickChannel(false, current, releases)
    if stable or not current.prerelease then
        return stable, stable_status
    end
    return pickChannel(true, current, releases)
end

local function checkUrl(url: string): string
    if not ascii.startsWithIgnoreCase(url, "https://") then
        error("refused non-https url", 0)
    end
    local host = uri.parse(url).host
    if not host or not ALLOWED_HOSTS[host:lower()] then
        error("refused host", 0)
    end
    return url
end

local function nextUrl(current: string, location: string): string
    local target = string.match(location, "^%s*(.-)%s*$") or ""
    if string.byte(target, 1) == 47 and string.byte(target, 2) ~= 47 then -- '/', '/'
        local parsed = uri.parse(current)
        if not parsed.host then
            error("bad redirect", 0)
        end
        return checkUrl(
            `https://{parsed.host:lower()}{if parsed.port and parsed.port ~= 443 then `:{parsed.port}` else ""}{target}`
        )
    end
    return checkUrl(target)
end

local function fetch(url: string, options: any)
    local current = checkUrl(url)
    for hop = 1, REDIRECT_LIMIT + 1 do
        local response = client.request(current, options)
        if response.code < 300 or response.code >= 400 then
            return response
        end
        if hop > REDIRECT_LIMIT then
            error("too many redirects", 0)
        end
        local location = response.headers.location
        if not location or location == "" then
            error("redirect without location", 0)
        end
        current = nextUrl(current, location)
    end
    error("too many redirects", 0)
end

local function checkDigest(body: buffer, digest: string)
    local hex = string.match(digest, "^[Ss][Hh][Aa]256:([0-9a-fA-F]+)$")
    if not hex or #hex ~= 64 then
        error("bad digest", 0)
    end
    local hash = zune.crypto.createHash("sha256")
    hash:update(body)
    if not zune.crypto.timingSafeEql(hash:digest("hex"):lower(), hex:lower()) then
        error("digest mismatch", 0)
    end
end

local function clearPath(path: string)
    local kind = fs.stat(path).kind
    if kind == "directory" then
        fs.deleteDir(path, true)
    elseif kind ~= "none" then
        fs.deleteFile(path)
    end
end

function upgrade.install(runtime_dir: string, archive: buffer)
    local parent = fs.path.dirname(runtime_dir) or error("bad runtime path", 0)
    fs.makeDir(parent, true)
    local stage = fs.path.join(parent, ".runtime.tmp")
    clearPath(stage)
    fs.makeDir(stage)

    local found = false
    local unpacked, err = pcall(function()
        local cursor = zip.iterate(archive)
        while true do
            local entry = cursor:next()
            if not entry then
                break
            end
            local rel = upgrade.entryPath(entry.path)
            if not rel then
                error("unsafe zip path", 0)
            end
            local slash = string.byte(rel, -1) == 47 -- '/'
            local directory = entry.kind == "dir" or slash
            local clean = if slash then string.sub(rel, 1, -2) else rel
            if clean == "" then
                error("unsafe zip path", 0)
            end
            local dest = stage
            for _, part in string.split(clean, "/") do
                if part ~= "" then
                    dest = fs.path.join(dest, part)
                end
            end
            if directory then
                fs.makeDir(dest, true)
            else
                local dir = fs.path.dirname(dest)
                if dir then
                    fs.makeDir(dir, true)
                end
                fs.writeFile(dest, entry:bytes())
                if clean == BIN then
                    found = true
                end
            end
        end
        if not found then
            error(`zip missing {BIN}`, 0)
        end
        if not IS_WINDOWS then
            io.cwd():setFilePermissions(fs.path.join(stage, BIN), EXEC_MODE)
        end
    end)
    if not unpacked then
        pcall(clearPath, stage)
        error(err, 0)
    end

    local bak = upgrade.backupPath(runtime_dir)
    local old = fs.path.join(parent, ".runtime.old")
    pcall(clearPath, old)
    local had_runtime = fs.stat(runtime_dir).kind ~= "none"
    local had_bak = fs.stat(bak).kind ~= "none"
    if had_bak then
        local hold_ok, hold_err = pcall(fs.move, bak, old, true)
        if not hold_ok then
            pcall(clearPath, stage)
            error(hold_err, 0)
        end
    end
    if had_runtime then
        local park_ok, park_err = pcall(fs.move, runtime_dir, bak, true)
        if not park_ok then
            if had_bak and fs.stat(bak).kind == "none" then
                pcall(fs.move, old, bak, true)
            end
            pcall(clearPath, stage)
            error(park_err, 0)
        end
    end
    local swap_ok, swap_err = pcall(fs.move, stage, runtime_dir, true)
    if not swap_ok then
        if had_runtime and fs.stat(runtime_dir).kind == "none" and fs.stat(bak).kind ~= "none" then
            pcall(fs.move, bak, runtime_dir, true)
        end
        if had_bak and fs.stat(bak).kind == "none" and fs.stat(old).kind ~= "none" then
            pcall(fs.move, old, bak, true)
        end
        pcall(clearPath, stage)
        error(swap_err, 0)
    end
    pcall(clearPath, old)
end

function upgrade.revert(runtime_dir: string)
    local bak = upgrade.backupPath(runtime_dir)
    if fs.stat(bak).kind ~= "directory" then
        error("no backup available to revert", 0)
    end
    if fs.stat(runtime_dir).kind == "none" then
        fs.move(bak, runtime_dir, true)
        return
    end
    local parent = fs.path.dirname(runtime_dir) or error("bad runtime path", 0)
    local swap = fs.path.join(parent, ".runtime.swap")
    pcall(clearPath, swap)
    fs.move(runtime_dir, swap, true)
    local ok, err = pcall(fs.move, bak, runtime_dir, true)
    if not ok then
        if fs.stat(runtime_dir).kind == "none" then
            pcall(fs.move, swap, runtime_dir, true)
        end
        error(err, 0)
    end
    local back_ok, back_err = pcall(fs.move, swap, bak, true)
    if not back_ok then
        if fs.stat(bak).kind == "none" then
            pcall(fs.move, runtime_dir, bak, true)
        end
        if fs.stat(runtime_dir).kind == "none" then
            pcall(fs.move, swap, runtime_dir, true)
        end
        error(back_err, 0)
    end
end

local function channel(): (Channel, boolean)
    local mode: Channel? = nil
    local revert = false
    for i = 2, #process.args do
        local arg = process.args[i]
        if arg == "--revert" then
            revert = true
        elseif arg == "--canary" or arg == "--stable" then
            local picked: Channel = if arg == "--canary" then "canary" else "stable"
            if mode and mode ~= picked then
                fail("usage", USAGE)
            end
            mode = picked
        else
            fail("usage", USAGE)
        end
    end
    if revert and mode then
        fail("usage", USAGE)
    end
    return mode or "auto", revert
end

local function currentBuild(): Build
    local name = _RUNTIME.version.display
    local version = SemanticVersion.parse(name)
    if not version then
        error("bad runtime version", 0)
    end
    return {
        name = name,
        version = version,
        prerelease = _RUNTIME.version.semantic.build ~= nil,
    }
end

local function within(root: string, path: string): boolean
    local base = canonical(root)
    local child = canonical(path)
    if child == base then
        return true
    end
    local sep = if IS_WINDOWS then "\\" else "/"
    if string.sub(base, -1) ~= sep then
        base ..= sep
    end
    return string.sub(child, 1, #base) == base
end

local mode, revert = channel()
local profile = process.env.USERPROFILE
local user_home = if IS_WINDOWS and profile and profile ~= "" then profile else process.env.HOME
if not user_home or user_home == "" then
    fail("error", "home is not set")
end

local runtime_dir = upgrade.runtimeDir(user_home)
if not upgrade.isManagedInstall(process.getExePath(), user_home) then
    fail("error", `zune is not installed in '{runtime_dir}' (upgrade via your package manager)`)
end

local cwd = fs.realPathAlloc(io.cwd())
if within(runtime_dir, cwd) then
    fail("error", `cannot rename '{runtime_dir}' from working directory '{cwd}'`)
end

if revert then
    upgrade.revert(runtime_dir)
    print(`{ansi.green}reverted{ansi.reset} {runtime_dir}`)
    return
end

local asset = upgrade.assetName(zune.platform.os, zune.platform.cpu.arch, zune.platform.abi)

local list_res = fetch(REPO_API, {
    headers = {
        Accept = "application/vnd.github+json",
        ["User-Agent"] = `zune/{_RUNTIME.version.display}`,
    },
    max_body_size = LIST_LIMIT,
    timeout = 30,
})
if not list_res.ok or type(list_res.body) ~= "buffer" then
    fail("error", "release list failed")
    return
end

local current = currentBuild()
local chosen, status = upgrade.pick(mode, current, upgrade.parseReleases(buffer.tostring(list_res.body), asset))
if not chosen then
    if status == "already" then
        print(`{ansi.green}already on{ansi.reset} {current.name}`)
    else
        print(`{ansi.yellow}no newer release for{ansi.reset} {current.name}`)
    end
    return
end
if not chosen.url or not chosen.digest then
    fail("error", "release missing download url or digest")
    return
end

print(`downloading {chosen.name}...`)
local zip_res = fetch(chosen.url, {
    headers = {
        ["User-Agent"] = `zune/{_RUNTIME.version.display}`,
    },
    max_body_size = ZIP_LIMIT,
    timeout = 120,
})
if not zip_res.ok or type(zip_res.body) ~= "buffer" then
    fail("error", "download failed")
    return
end

checkDigest(zip_res.body, chosen.digest)
upgrade.install(runtime_dir, zip_res.body)

print(`{ansi.green}upgraded{ansi.reset} {current.name} -> {chosen.name}`)
