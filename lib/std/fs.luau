--!strict
--!optimize 2

local io = require("./io")

local fs = setmetatable({}, { __index = zune.fs })

function fs.readFile(path: string): string
    local file = io.cwd():openFile(path, { mode = "r" })
    local reader = io.createPosReader(file)
    local buf = reader:readRemainingAlloc()
    file:close()
    return buffer.tostring(buf)
end

function fs.readFileBytes(path: string): buffer
    local file = io.cwd():openFile(path, { mode = "r" })
    local reader = io.createPosReader(file)
    local buf = reader:readRemainingAlloc()
    file:close()
    return buf
end

function fs.writeFile(path: string, content: string | buffer)
    local file = io.cwd():createFile(path, {
        truncate = true,
        nonblocking = true,
    })
    local writer = io.createPosWriter(file)
    local ok, err = pcall(function(): string?
        return writer:writeAll(content)
    end)
    file:close()
    if not ok or err then
        error(err, 0)
    end
end

function fs.entries(target: string | Dir): { DirectoryEntry }
    local dir: Dir
    local owned = false
    if type(target) == "string" then
        dir = io.cwd():openDir(target, { iterate = true })
        owned = true
    else
        dir = target
    end
    local entries: { DirectoryEntry } = {}
    local iter = dir:iterate()
    while true do
        local entry = iter:next()
        if not entry then
            break
        end
        table.insert(entries, entry)
    end
    if owned then
        dir:close()
    end
    return entries
end

type SafeDescriptorStat =
    | {
        kind: "none",
    }
    | {
        kind: DescriptorKind,
        inode: number,
        nlink: number,
        mode: number,
        block_size: number,
        changed_at: number,
        modified_at: number,
        accessed_at: number,
        size: number,
    }

function fs.statFile(dir: Dir, path: string): SafeDescriptorStat
    local ok, result = pcall(function()
        return dir:statFile(path, { follow_symlinks = true })
    end)
    if not ok then
        if (result :: any) == "FileNotFound" or (result :: any) == "NotDir" then
            return { kind = "none" }
        end
        error(result)
    end
    return result
end

function fs.stat(path: string)
    return fs.statFile(io.cwd(), path)
end

function fs.exists(path: string): boolean
    return fs.stat(path).kind ~= "none"
end

function fs.realPathFileAlloc(dir: Dir, path: string)
    local b = buffer.create(fs.path.max_path_bytes)
    local amt = dir:realPathFile(path, b)
    return buffer.readstring(b, 0, amt)
end

function fs.realPathAlloc(fd: Dir | File)
    local b = buffer.create(fs.path.max_path_bytes)
    local amt = fd:realPath(b)
    return buffer.readstring(b, 0, amt)
end

@deprecated
function fs.realPath(path: string)
    return fs.realPathFileAlloc(io.cwd(), path)
end

export type CreateOptions = {
    read: boolean?,
    exclusive: boolean?,
    truncate: boolean?,
    mode: number?,
    nonblocking: boolean?,
}
function fs.createFile(path: string, opts: CreateOptions?)
    local options = opts or {} :: CreateOptions
    local create_opts: CreateFileOptions = {
        read = if options.read == nil then true else options.read,
        exclusive = options.exclusive == true,
        truncate = if options.truncate == nil then true else options.truncate,
        nonblocking = if options.nonblocking == nil then true else options.nonblocking,
    }
    if options.mode then
        create_opts.permissions = options.mode
    end
    return io.cwd():createFile(path, create_opts)
end

export type OpenOptions = {
    mode: string?,
}
function fs.openFile(path: string, opts: OpenOptions?)
    local options = opts or {} :: OpenOptions
    return io.cwd():openFile(path, {
        mode = options.mode,
    })
end

function fs.deleteFile(path: string)
    io.cwd():deleteFile(path)
end

function fs.makeDir(path: string, recursive: boolean?)
    if recursive then
        io.cwd():createDirPath(path)
    else
        io.cwd():createDir(path)
    end
end

function fs.deleteDir(path: string, recursive: boolean?)
    if recursive then
        io.cwd():deleteTree(path)
    else
        io.cwd():deleteDir(path)
    end
end

function fs.move(src: string, dest: string, overwrite: boolean?)
    local dir = io.cwd()
    if overwrite then
        dir:rename(src, dir, dest)
    else
        dir:renamePreserve(src, dir, dest)
    end
end

local function copyDirectory(src_dir: Dir, dest_dir: Dir, overwrite: boolean?)
    local iter = src_dir:iterate()
    local ok, err = pcall(function()
        while true do
            local entry = iter:next()
            if not entry then
                break
            end
            if entry.kind == "directory" then
                local sub_src = src_dir:openDir(entry.name, { iterate = true })
                local sub_dest: Dir? = nil
                local sub_ok, sub_err = pcall(function()
                    if fs.statFile(dest_dir, entry.name).kind ~= "directory" then
                        dest_dir:createDir(entry.name)
                    elseif not overwrite then
                        error("PathAlreadyExists", 0)
                    end
                    sub_dest = dest_dir:openDir(entry.name)
                    copyDirectory(sub_src, sub_dest :: Dir, overwrite)
                end)
                if sub_dest then
                    sub_dest:close()
                end
                sub_src:close()
                if not sub_ok then
                    error(sub_err, 0)
                end
            else
                src_dir:copyFile(entry.name, dest_dir, entry.name, {
                    replace = overwrite,
                })
            end
        end
    end)
    iter:close()
    if not ok then
        error(err, 0)
    end
end

function fs.copy(src: string, dest: string, overwrite: boolean?)
    local dir = io.cwd()
    local stat = fs.statFile(dir, src)
    if stat.kind == "directory" then
        local source_dir = dir:openDir(src, { iterate = true })
        local target_dir: Dir? = nil
        local ok, err = pcall(function()
            if fs.statFile(dir, dest).kind ~= "directory" then
                dir:createDir(dest)
            elseif not overwrite then
                error("PathAlreadyExists", 0)
            end
            target_dir = dir:openDir(dest)
            copyDirectory(source_dir, target_dir :: Dir, overwrite)
        end)
        if target_dir then
            target_dir:close()
        end
        source_dir:close()
        if not ok then
            error(err, 0)
        end
        return
    end
    dir:copyFile(src, dir, dest, {
        replace = overwrite,
        make_path = true,
    })
end

function fs.symlink(target: string, link: string)
    local dir = io.cwd()
    local absolute = fs.realPathFileAlloc(dir, target)
    dir:symLink(absolute, link, {
        is_directory = fs.statFile(dir, target).kind == "directory",
    })
end

return fs
