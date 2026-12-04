local Crypto = require("weread.lib.crypto")
local ChapterDecode = require("weread.lib.chapter_decode")
local FileIdentity = require("weread.lib.book_file_identity")
local PositionSource = require("weread.lib.position_source")
local ReaderState = require("weread.lib.reader_state")
local ReaderContext = require("weread.lib.reader_context")
local WeRead = require("weread.lib.protocol")
local logger = require("weread.lib.logger")

local Content = {}
local ENOENT = 2 -- POSIX: no such file or directory.
-- Forward declarations used by the resumable-download checkpoint helpers.
local xml_escape
local body_fragment

local function position_error(saving)
    local tr = require("weread.lib.i18n").tr
    error(tr(saving and "Could not save the original chapter data. Check storage and try again."
        or "Could not verify the downloaded chapter data. Please download again."), 0)
end

function Content.store_position_source(workspace, book, chapter, source)
    if not source then return nil end
    local receipt = PositionSource.store(workspace, source, book.book_id or book.bookId,
        chapter.chapterUid or chapter.chapterId)
    if not receipt then position_error(true) end
    return receipt
end

local function basename_safe(value)
    value = tostring(value or ""):gsub("[^%w%._-]", "_")
    if value == "" then
        value = "weread"
    end
    return value
end

-- Directory name a book is stored under (sanitized book id). Exposed so the
-- local-cache scanner can match on-disk directory names against shelf book ids.
function Content.book_dir_name(book_id)
    return basename_safe(book_id)
end

function Content.book_cache_dir(settings, book_id)
    return settings.cache_dir .. "/" .. Content.book_dir_name(book_id)
end

-- Resolve where a book's files actually live. The current settings.cache_dir may
-- differ from where a book was downloaded (the user changed it since), so prefer
-- concrete evidence of the real location: an explicit book.cache_dir (set when any
-- file — chapter or MP article — is written), then the directory of a stored
-- cached_file/chapter path, and only as a last resort the path recomputed under
-- the current root. This keeps deletion, stats and moves on the real files instead
-- of orphaning them. MP article-only books have no cached_file, so book.cache_dir
-- is the only thing that pins them down.
function Content.book_resolved_dir(settings, book_id, book)
    if book and type(book.cache_dir) == "string" and book.cache_dir ~= "" then
        return book.cache_dir
    end
    local function dirname(path)
        if type(path) == "string" then
            return path:match("^(.*)/[^/]+$")
        end
    end
    local dir = book and dirname(book.cached_full_book or book.cached_file)
    if not dir and book and type(book.cached_chapters) == "table" then
        for _i, chapter_path in pairs(book.cached_chapters) do
            dir = dirname(chapter_path)
            if dir then
                break
            end
        end
    end
    return dir or Content.book_cache_dir(settings, book_id)
end

function Content.catalog_cache_path(settings, book)
    local book_id = book and (book.book_id or book.bookId)
    if not book_id then
        return nil
    end
    return Content.book_resolved_dir(settings, book_id, book) .. "/catalog.json"
end

function Content.encode_catalog_cache(client, chapters)
    if type(chapters) ~= "table" then
        return false, "chapter list is not a table"
    end
    local ok, encoded = pcall(function()
        return client:json_encode({
            version = 1,
            updated_at = os.time(),
            chapters = chapters,
        })
    end)
    if not ok then
        return false, encoded
    end
    if type(encoded) ~= "string" then
        return false, "could not encode chapter list"
    end
    return encoded
end

function Content.save_catalog_cache(client, settings, book, chapters, encoded)
    if type(chapters) ~= "table" then
        return false, "chapter list is not a table"
    end
    local path = Content.catalog_cache_path(settings, book)
    if not path then
        return false, "missing book id"
    end
    local dir = path:match("^(.*)/[^/]+$")
    os.execute("mkdir -p " .. string.format("%q", dir))
    if type(encoded) ~= "string" then
        local err
        encoded, err = Content.encode_catalog_cache(client, chapters)
        if not encoded then return false, err end
    end
    local tmp_path = path .. ".tmp"
    local file, err = io.open(tmp_path, "wb")
    if not file then
        return false, err
    end
    local write_ok, write_err = file:write(encoded)
    local close_ok, close_err = file:close()
    if not write_ok or not close_ok then
        os.remove(tmp_path)
        return false, write_err or close_err
    end
    local rename_ok, rename_err = os.rename(tmp_path, path)
    if not rename_ok then
        os.remove(tmp_path)
        return false, rename_err
    end
    book.cache_dir = dir
    return true, path
end

function Content.load_catalog_cache(client, settings, book)
    local path = Content.catalog_cache_path(settings, book)
    if not path then
        return nil
    end
    local file = io.open(path, "rb")
    if not file then
        return nil
    end
    local encoded = file:read("*a")
    file:close()
    local ok, decoded = pcall(function()
        return client:json_decode(encoded)
    end)
    if not ok or type(decoded) ~= "table" then
        logger.warn("ignore invalid catalog cache:", path)
        return nil
    end
    local chapters = decoded.chapters
    if type(chapters) ~= "table" then
        return nil
    end
    book.chapters = chapters
    return chapters
end

local function filename_safe(value)
    value = tostring(value or ""):gsub("[%z%c/\\:%*%?\"<>|]", "_")
    value = value:gsub("^%s+", ""):gsub("%s+$", "")
    value = value:gsub("%s+", " ")
    if value == "" then
        value = "weread"
    end
    return value
end

function Content.book_epub_path(settings, book, suffix)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    return dir .. "/" .. filename_safe((book.title or "WeRead") .. " - " .. (suffix or "book")) .. ".epub"
end

local function item_id(prefix, value)
    return prefix .. basename_safe(value):gsub("%.", "_")
end

local function utc_modified()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function media_type_for(data)
    if data:sub(1, 8) == "\137PNG\r\n\026\n" then
        return ".png", "image/png"
    elseif data:sub(1, 3) == "\255\216\255" then
        return ".jpg", "image/jpeg"
    elseif data:sub(1, 6) == "GIF87a" or data:sub(1, 6) == "GIF89a" then
        return ".gif", "image/gif"
    elseif data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
        return ".webp", "image/webp"
    end
    return ".bin", "application/octet-stream"
end

local function media_type_for_file(path)
    local file, err = io.open(path, "rb")
    if not file then return nil, nil, err end
    local head = file:read(12) or ""
    file:close()
    return media_type_for(head)
end

local function trim_nulls(value)
    return tostring(value or ""):gsub("%z.*$", ""):gsub("%s+$", "")
end

local function tar_entries(data)
    local entries = {}
    local offset = 1
    while offset + 511 <= #data do
        local header = data:sub(offset, offset + 511)
        if header:match("^%z+$") then
            break
        end
        local name = trim_nulls(header:sub(1, 100))
        local size_text = trim_nulls(header:sub(125, 136)):gsub("%s", "")
        local size = tonumber(size_text, 8) or 0
        local typeflag = header:sub(157, 157)
        local body_start = offset + 512
        local body_end = body_start + size - 1
        if name ~= "" and (typeflag == "0" or typeflag == "" or typeflag == "\0") and size > 0 then
            table.insert(entries, {
                name = name,
                data = data:sub(body_start, body_end),
            })
        end
        offset = body_start + math.ceil(size / 512) * 512
    end
    return entries
end

local function basename(path)
    return tostring(path or ""):match("([^/]+)$") or tostring(path or "")
end

local function unique_asset_name(used, name, ext)
    local base = filename_safe(name)
    if not base:lower():match(ext:gsub("%.", "%%.") .. "$") then
        base = base .. ext
    end
    local candidate = base
    local index = 2
    while used[candidate] do
        local stem = base:gsub("%.[^%.]+$", "")
        candidate = stem .. "-" .. tostring(index) .. ext
        index = index + 1
    end
    used[candidate] = true
    return candidate
end

local function make_path(path)
    local ok, util = pcall(require, "util")
    if ok and util and util.makePath then
        local made, err = util.makePath(path)
        if not made then error(err or ("could not create directory: " .. path)) end
        return
    end
    local result = os.execute("mkdir -p " .. string.format("%q", path))
    if result ~= true and result ~= 0 then
        error("could not create directory: " .. path)
    end
end

local atomic_write
local DOWNLOAD_WORKSPACES = ".weread-download-resume"
local DOWNLOAD_CATALOG_LIMIT = 32 * 1024 * 1024

local function parent_dir(path)
    return path:match("^(.*)/[^/]+$")
end

local function sync_directory(path)
    local called, synced = pcall(require('ffi/util').fsyncDirectory, path)
    if called and synced == true then return true end
    return nil, "could not synchronize download directory"
end

local function sync_open_file(file)
    local called, synced = pcall(require('ffi/util').fsyncOpenedFile, file, true)
    if called and synced == true then return true end
    return nil, "could not synchronize download file"
end

local function sync_file(path)
    local file, err = io.open(path, 'rb')
    if not file then return nil, err end
    local synced, sync_err = sync_open_file(file)
    local closed, close_err = file:close()
    if synced and closed then return true end
    return nil, sync_err or close_err
end

local function scoped_workspace(path)
    local parent, slot, tail = path:match("(.*%/%.weread%-download%-resume)/([0-9a-f]+)(.*)$")
    if slot and #slot == 64 and (tail == "" or tail == "/rendered-text" or tail == "/package-images") then
        return parent, tail
    end
end

local function remove_selection_tree(path)
    local lfs = require("libs/libkoreader-lfs")
    local mode = lfs.symlinkattributes(path, "mode")
    if not mode then return true end
    if mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                local ok, err = remove_selection_tree(path .. "/" .. name)
                if not ok then return nil, err end
            end
        end
    end
    return os.remove(path)
end

local function remove_tree(path)
    if type(path) ~= "string" then return nil, "invalid download workspace" end
    local parent, tail = scoped_workspace(path)
    if not parent and (not path:match("/%.weread%-download%-%d+%-%d+$")
            and not path:match("/%.weread%-download%-resume%-full$")
            and not path:match("/%.weread%-download%-resume%-full/rendered%-text$")
            and not path:match("/%.weread%-download%-resume%-full/package%-images$")
            and not path:match("/%.weread%-download%-resume%-selected$")
            and not path:match("/%.weread%-download%-resume%-selected/rendered%-text$")) then
        return nil, "refusing to remove an invalid download workspace"
    end
    if parent or path:match("/%.weread%-download%-resume%-selected") then
        if parent then
            local mode = require("libs/libkoreader-lfs").symlinkattributes(parent, "mode")
            if not mode then return true end
            if mode ~= "directory" then return nil, "invalid download workspace parent" end
        end
        local called, removed, err = pcall(remove_selection_tree, path)
        if not called then return nil, removed end
        if removed and tail == "" then os.remove(parent) end
        return removed, err
    end
    local ok, ffiutil = pcall(require, "ffi/util")
    if not ok or not ffiutil or not ffiutil.purgeDir then
        return nil, "directory cleanup unavailable"
    end
    local called, removed, err = pcall(ffiutil.purgeDir, path)
    if not called then return nil, removed end
    if removed == false then return nil, err end
    return true
end

function Content.full_download_workspace_parent(book_dir)
    return book_dir .. "/" .. DOWNLOAD_WORKSPACES
end

function Content.full_download_workspace_dir(book_dir, selected, slot)
    if slot ~= nil then
        if type(slot) == "string" and #slot == 64 and slot:match("^[0-9a-f]+$") then
            return Content.full_download_workspace_parent(book_dir) .. "/" .. slot
        end
        return nil
    end
    return book_dir .. (selected and "/.weread-download-resume-selected" or "/.weread-download-resume-full")
end

-- Keep working files outside the settings database for restart recovery.
function Content.open_full_download_workspace(settings, book, selection, reset_selection, existing_only, slot)
    local book_id = book.book_id or book.bookId
    local book_dir = Content.book_resolved_dir(settings, book_id, book)
    local workspace = Content.full_download_workspace_dir(book_dir, selection, slot)
    if not workspace then return end
    local lfs
    if slot then
        lfs = require("libs/libkoreader-lfs")
        for _, path in ipairs({book_dir, Content.full_download_workspace_parent(book_dir), workspace}) do
            local mode = lfs.symlinkattributes(path, "mode")
            if mode ~= "directory" and (existing_only or mode) then return end
        end
    end
    if existing_only then
        lfs = lfs or require("libs/libkoreader-lfs")
        if lfs.symlinkattributes(book_dir, "mode") ~= "directory"
            or lfs.symlinkattributes(workspace, "mode") ~= "directory" then return end
    else
        make_path(book_dir)
    end
    if selection then
        lfs = lfs or require("libs/libkoreader-lfs")
        local marker = workspace .. "/selection"
        local file = lfs.symlinkattributes(workspace, "mode") == "directory"
            and lfs.symlinkattributes(marker, "mode") == "file" and io.open(marker, "rb")
        local previous = file and file:read(65)
        if file then file:close() end
        if existing_only and previous ~= selection then return end
        -- The caller claims the plan before opening its workspace. The scope
        -- binds the shared stylesheet and chapter indexes to this account.
        if not existing_only and (reset_selection or previous ~= selection) then
            local ok, err = remove_tree(workspace)
            if not ok then error(err or "could not reset selected chapter workspace", 0) end
            make_path(workspace)
            ok, err = atomic_write(marker, selection)
            if not ok then error(err or "could not identify selected chapter workspace", 0) end
        end
    end
    local incoming_dir = workspace .. "/incoming"
    local asset_dir = workspace .. "/images"
    local text_dir = workspace .. "/text"
    local checkpoint_dir = workspace .. "/checkpoints"
    local rendered_text_dir = workspace .. "/rendered-text"
    local style_dir = workspace .. "/styles"
    local asset_receipt_dir = workspace .. "/native-asset-receipts"
    local web_asset_receipt_dir = workspace .. "/web-asset-receipts"
    for _, directory in ipairs({incoming_dir, asset_dir, text_dir, checkpoint_dir, rendered_text_dir,
        style_dir, asset_receipt_dir, web_asset_receipt_dir}) do
        if existing_only or slot then
            local mode = lfs.symlinkattributes(directory, "mode")
            if mode ~= "directory" and (mode or existing_only and directory ~= rendered_text_dir) then return end
        end
        if not existing_only then make_path(directory) end
    end
    book.cache_dir = book_dir
    -- A killed worker can leave a native image's temporary file. The full
    -- workspace is book-locked before opening; remove only our well-formed
    -- regular partials so they cannot be swept into the streamed EPUB.
    local has_lfs,fs=pcall(require,'libs/libkoreader-lfs')
    if not has_lfs then has_lfs,fs=pcall(require,'lfs') end
    if not existing_only and has_lfs and fs.symlinkattributes then
        if fs.symlinkattributes(asset_dir,'mode')~='directory' then error('invalid download image directory',0) end
        for name in fs.dir(asset_dir) do
            local digest,extension=name:match('^eink%-([0-9a-f]+)%.([a-z]+)%.part$')
            if digest and #digest==64 and ({png=true,jpg=true,gif=true,webp=true})[extension] then
                local path=asset_dir..'/'..name
                if fs.symlinkattributes(path,'mode')~='file' or not os.remove(path) then
                    error('invalid partial download image',0)
                end
            end
        end
    end
    local scope=settings.get_auth_scope and settings:get_auth_scope()
    local native_owner
    if scope and type(scope.vid)=='string' and scope.vid:match('^[1-9]%d*$') and #scope.vid<=32
        and settings.auth_scope_matches and settings:auth_scope_matches(scope) then
        native_owner=Crypto.sha256_hex('weread-native-full-owner-v1\0'..scope.vid)
    end
    return {
        path = workspace,
        slot = slot,
        selection = not not selection,
        incoming_dir = incoming_dir,
        asset_dir = asset_dir,
        text_dir = text_dir,
        checkpoint_dir = checkpoint_dir,
        rendered_text_dir = rendered_text_dir,
        style_dir = style_dir,
        asset_receipt_dir = asset_receipt_dir,
        web_asset_receipt_dir = web_asset_receipt_dir,
        native_owner = native_owner,
        book_id = tostring(book_id),
        resumable = true,
    }
end

function Content.download_catalog_path(workspace)
    return workspace.path .. "/catalog.json"
end

local function save_catalog_file(path, catalog)
    local fs = require("libs/libkoreader-lfs")
    local mode = fs.symlinkattributes(path, "mode")
    local temporary = fs.symlinkattributes(path .. ".part", "mode")
    if mode and mode ~= "file" or temporary and temporary ~= "file" then return false end
    local ok, encoded = pcall(require("json").encode, catalog)
    return ok and type(encoded) == "string" and #encoded <= DOWNLOAD_CATALOG_LIMIT and atomic_write(path, encoded, true)
end

function Content.save_download_catalog(workspace, chapters, complete)
    local path = Content.download_catalog_path(workspace)
    if not complete then
        local _, saved_complete = Content.load_download_catalog(workspace)
        if saved_complete then return sync_file(path) and sync_directory(workspace.path) end
    end
    return save_catalog_file(path, {chapters=chapters, complete=complete==true})
end

local function load_catalog_file(path)
    if require("libs/libkoreader-lfs").symlinkattributes(path, "mode") ~= "file" then return end
    local file = io.open(path, "rb")
    if not file then return end
    local encoded = file:read(DOWNLOAD_CATALOG_LIMIT + 1)
    file:close()
    if not encoded or #encoded > DOWNLOAD_CATALOG_LIMIT then return end
    local ok, catalog = pcall(require("json").decode, encoded)
    if ok and type(catalog) == "table" then return catalog end
end

function Content.load_download_catalog(workspace)
    local catalog = load_catalog_file(Content.download_catalog_path(workspace))
    if not catalog then return end
    if type(catalog.chapters) == "table" then return catalog.chapters, catalog.complete == true end
    return catalog
end

Content.save_retained_link_catalog = save_catalog_file
Content.load_retained_link_catalog = load_catalog_file

local function workspace_chapter_name(chapter_index)
    return string.format("chapter-%03d.xhtml", tonumber(chapter_index) or 0)
end

local function workspace_chapter_marker(chapter)
    return "<!-- weread-chapter-uid: "
        .. basename_safe(chapter and chapter.chapterUid or "unknown") .. " -->"
end

local function workspace_chapter_path(workspace, chapter_index)
    if not workspace or not workspace.text_dir then return nil end
    return workspace.text_dir .. "/" .. workspace_chapter_name(chapter_index)
end

local function checkpoint_payload_path(path, alternate)
    return path and alternate and path .. ".alternate" or path
end

function Content.full_download_checkpoint_path(workspace, _chapter, chapter_index)
    if not workspace or not workspace.checkpoint_dir then return nil end
    return workspace.checkpoint_dir .. "/" .. workspace_chapter_name(chapter_index) .. ".meta"
end

-- A paused task can have a long catalog and very few completed chapters.
-- Enumerate its committed receipt names before opening any chapter files.
function Content.full_download_checkpoint_indices(workspace, chapters, current)
    local directory=workspace and workspace.checkpoint_dir
    if not directory or not chapters or #chapters==0 then return {} end
    local ok,fs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,fs=pcall(require,'lfs') end
    if ok and fs.dir then
        local scanned,indices=pcall(function()
            local found,visited={},0
            local next_name,handle=fs.dir(directory)
            for name in next_name,handle do
                visited=visited+1
                if current and visited%32==1 and not current() then
                    if handle then handle:close() end
                    return {}
                end
                local index=tonumber(name:match('^chapter%-(%d+)%.xhtml%.meta$'))
                if index and chapters[index] and name==workspace_chapter_name(index)..'.meta' then
                    found[#found+1]=index
                end
            end
            table.sort(found)
            return found
        end)
        if scanned then return indices end
    end
    -- Direct lookups are still allowed if a filesystem cannot list the directory.
    local indices={}
    for index in ipairs(chapters) do indices[index]=index end
    return indices
end

function Content.full_download_rendered_chapter_path(workspace, _chapter, chapter_index)
    if not workspace or not workspace.rendered_text_dir then return nil end
    return workspace.rendered_text_dir .. "/" .. workspace_chapter_name(chapter_index)
end

local read_full_download_checkpoint
local MAX_FULL_STYLE_BYTES=16*1024*1024
local NATIVE_IMAGE_MIME={png='image/png',jpg='image/jpeg',gif='image/gif',webp='image/webp'}
local function full_style_path(workspace, digest)
    if type(digest)~='string' or #digest~=64 or not digest:match('^[0-9a-f]+$')
        or not workspace or type(workspace.style_dir)~='string' then return nil end
    return workspace.style_dir..'/eink-'..digest..'.css'
end
local MAX_CHAPTER_IMAGE_BYTES = 8 * 1024 * 1024
local function read_bounded_resource(path, maximum)
    local file=io.open(path,'rb')
    if not file then return end
    local data,read_error=file:read(maximum+1)
    local closed=file:close()
    data=data or ''
    if closed and not read_error and #data<=maximum then return data end
end

local function resource_digest(path, maximum)
    local data=read_bounded_resource(path,maximum)
    if data then return #data,Crypto.sha256_hex(data) end
end

local function stylesheet_digest(path)
    return resource_digest(path,MAX_FULL_STYLE_BYTES)
end

local function image_digest(path)
    return resource_digest(path,MAX_CHAPTER_IMAGE_BYTES)
end

local function full_style_valid(workspace,digest,checks)
    local path=full_style_path(workspace,digest)
    if not path then return false end
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if ok and lfs.symlinkattributes and (lfs.symlinkattributes(workspace.style_dir,'mode')~='directory'
        or lfs.symlinkattributes(path,'mode')~='file') then return false end
    local _,actual=(checks and checks.style or stylesheet_digest)(path)
    return actual==digest
end
local function full_style_href(digest)
    return '../eink-style-'..digest..'.css'
end
local function full_style_link(digest)
    return '<link rel="stylesheet" type="text/css" href="'..(digest and full_style_href(digest) or '../style.css')..'"/>'
end
local function full_asset_receipt_path(workspace,digest)
    if type(digest)~='string' or #digest~=64 or not digest:match('^[0-9a-f]+$')
        or not workspace or type(workspace.asset_receipt_dir)~='string' then return nil end
    return workspace.asset_receipt_dir..'/assets-'..digest..'.txt'
end
local function native_asset_name(name)
    if type(name)~='string' then return nil end
    local digest,extension=name:match('^eink%-([0-9a-f]+)%.([a-z]+)$')
    if not digest or #digest~=64 or not NATIVE_IMAGE_MIME[extension] then return nil end
    return digest
end
local function full_asset_receipt_names(workspace,digest)
    local path=full_asset_receipt_path(workspace,digest)
    if not path or type(workspace.asset_dir)~='string' then return false end
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if ok and lfs.symlinkattributes and (lfs.symlinkattributes(workspace.asset_receipt_dir,'mode')~='directory'
        or lfs.symlinkattributes(workspace.asset_dir,'mode')~='directory'
        or lfs.symlinkattributes(path,'mode')~='file') then return false end
    local file=io.open(path,'rb');if not file then return false end
    local raw,read_error=file:read(200001);local closed=file:close()
    if read_error then return false end
    raw=raw or ''
    if not closed or not raw or #raw>200000 or Crypto.sha256_hex(raw)~=digest then return false end
    local names,previous={},nil
    for name in raw:gmatch('([^\n]+)\n') do
        if not native_asset_name(name) or previous and name<=previous or #names>=2048 then return nil end
        names[#names+1]=name;previous=name
    end
    if raw~=table.concat(names,'\n')..(#names>0 and '\n' or '') then return nil end
    return names
end
local function full_assets_valid(workspace,digest,checks)
    local names=full_asset_receipt_names(workspace,digest)
    if not names then return false end
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    local total=0
    for _,name in ipairs(names) do
        local expected=native_asset_name(name)
        local image_path=workspace.asset_dir..'/'..name
        if ok and lfs.symlinkattributes and lfs.symlinkattributes(image_path,'mode')~='file' then return false end
        local size,actual=(checks and checks.image or image_digest)(image_path)
        if not size or size==0 or actual~=expected then return false end
        total=total+size;if total>64*1024*1024 then return false end
    end
    return true,names
end

local function resource_checks(workspace)
    local Files=require('weread.lib.download_file_checks')
    return {style=Files.memoize(stylesheet_digest),image=Files.memoize(image_digest),
        web=require('weread.lib.web_image_receipt').batch_verifier(workspace)}
end

local function verify_checkpoint_resources(workspace,checkpoint,checks)
    if checkpoint[7] then
        if checkpoint[9]~=workspace.native_owner or not full_style_valid(workspace,checkpoint[7],checks) then
            return false
        end
        return full_assets_valid(workspace,checkpoint[8],checks)
    end
    if checkpoint[10] then
        if checkpoint[11]~=workspace.native_owner then return false end
        if checks then return checks.web(checkpoint[10]) end
        return require('weread.lib.web_image_receipt').verify(workspace,checkpoint[10])
    end
    return true
end

local function read_rendered_chapter(workspace, chapter, chapter_index, style, maximum)
    local path = Content.full_download_rendered_chapter_path(workspace, chapter, chapter_index)
    local file = path and io.open(path, "rb")
    if not file then return end
    local xhtml,err = file:read(maximum and maximum+1 or "*a")
    local closed = file:close()
    if not err and closed and xhtml and (not maximum or #xhtml<=maximum) and xhtml:find(workspace_chapter_marker(chapter),1,true)
        and xhtml:find(full_style_link(style),1,true) then return xhtml end
end

function Content.full_download_rendered_chapter_exists(workspace, chapter, chapter_index)
    local checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,chapter_index))}
    return checkpoint[1]==basename_safe(chapter and chapter.chapterUid or "unknown")
        and read_rendered_chapter(workspace,chapter,chapter_index,checkpoint[7])~=nil
        and verify_checkpoint_resources(workspace,checkpoint)==true
end

read_full_download_checkpoint = function(path)
    local file = path and io.open(path, "rb")
    if not file then return nil end
    local data = file:read(4097)
    local closed = file:close()
    if not closed or not data or #data > 4096 then return nil end
    local uid = data:match("^uid=([^\n]*)\n")
    local length = tonumber(data:match("\nlength=(%d+)\n"))
    local digest = data:match("\nsha256=([0-9a-f]+)\n")
    if not uid or not length or not digest then return nil end
    local receipt, receipt_count, style, style_count, assets, assets_count, owner, owner_count
    local web_images,web_count,web_owner,web_owner_count,scope,scope_count,alternate
    receipt_count,style_count,assets_count,owner_count,web_count,web_owner_count,scope_count = 0,0,0,0,0,0,0
    for line in data:gmatch("([^\n]*)\n") do
        local value = line:match("^position_receipt=(.*)$")
        if value then receipt, receipt_count = value, receipt_count + 1 end
        local style_value=line:match('^style_sha256=(.*)$')
        if style_value then style,style_count=style_value,style_count+1 end
        local asset_value=line:match('^assets_sha256=(.*)$')
        if asset_value then assets,assets_count=asset_value,assets_count+1 end
        local owner_value=line:match('^native_owner_sha256=(.*)$')
        if owner_value then owner,owner_count=owner_value,owner_count+1 end
        local web_value=line:match('^web_images_digest=(.*)$')
        if web_value then web_images,web_count=web_value,web_count+1 end
        local web_owner_value=line:match('^web_owner_sha256=(.*)$')
        if web_owner_value then web_owner,web_owner_count=web_owner_value,web_owner_count+1 end
        local scope_value=line:match('^download_scope=(.*)$')
        if scope_value then scope,scope_count=scope_value,scope_count+1 end
        local slot=line:match('^body_slot=(.*)$')
        if slot then
            if alternate or slot~='1' then return nil end
            alternate=true
        end
    end
    if receipt_count > 1 or (data:find("position_receipt", 1, true)
        and (receipt_count ~= 1 or #receipt ~= 64 or not receipt:match("^[0-9a-f]+$"))) then return nil end
    if style_count>1 or (data:find('style_sha256',1,true)
        and (style_count~=1 or #style~=64 or not style:match('^[0-9a-f]+$'))) then return nil end
    if assets_count>1 or (data:find('assets_sha256',1,true)
        and (assets_count~=1 or #assets~=64 or not assets:match('^[0-9a-f]+$')))
        or (style~=nil)~=(assets~=nil) or style and not receipt then return nil end
    if owner_count>1 or (data:find('native_owner_sha256',1,true)
        and (owner_count~=1 or #owner~=64 or not owner:match('^[0-9a-f]+$')))
        or (style~=nil)~=(owner~=nil) then return nil end
    if web_count>1 or (data:find('web_images_digest',1,true)
        and (web_count~=1 or #web_images~=64 or not web_images:match('^[0-9a-f]+$')))
        or web_owner_count>1 or (data:find('web_owner_sha256',1,true)
        and (web_owner_count~=1 or #web_owner~=64 or not web_owner:match('^[0-9a-f]+$')))
        or (web_images~=nil)~=(web_owner~=nil) or web_images and style then return nil end
    if scope_count>1 or scope and (#scope~=64 or not scope:match('^[0-9a-f]+$')) then return nil end
    return uid, length, digest, tonumber(data:match("\nsource_version=(%d+)\n")), data:match("\nsource_book=([^\n]*)\n"),
        receipt, style, assets, owner, web_images, web_owner, scope, alternate
end

function Content.full_download_chapter_path(workspace, chapter, chapter_index)
    local checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,chapter_index))}
    return checkpoint_payload_path(workspace_chapter_path(workspace,chapter_index),checkpoint[13])
end

local function matching_download_checkpoint(workspace, chapter, path, expected_version, require_web_images)
    local checkpoint={read_full_download_checkpoint(path)}
    local uid,version,book_id,style=checkpoint[1],checkpoint[4],checkpoint[5],checkpoint[7]
    if uid~=basename_safe(chapter and chapter.chapterUid or "unknown")
        or book_id and book_id~=workspace.book_id
        or expected_version and expected_version~=0 and version~=expected_version
        or workspace.offline_version~=nil and (not workspace.checkpoint_scope or checkpoint[12]~=workspace.checkpoint_scope
            or book_id~=workspace.book_id or version~=workspace.offline_version)
        or require_web_images and not (style or checkpoint[10]) then return end
    return checkpoint
end

local function verified_download_chapter(workspace, chapter, chapter_index, expected_version, require_web_images, checks, retain_source)
    local checkpoint=matching_download_checkpoint(workspace,chapter,
        Content.full_download_checkpoint_path(workspace,chapter,chapter_index),expected_version,require_web_images)
    if not checkpoint then return end
    local length,digest,receipt,style=checkpoint[2],checkpoint[3],checkpoint[6],checkpoint[7]
    local path = checkpoint_payload_path(workspace_chapter_path(workspace,chapter_index),checkpoint[13])
    local file = path and io.open(path, "rb")
    if not file then return end
    local xhtml,err = file:read("*a")
    local closed = file:close()
    if err or not closed or not xhtml or length~=#xhtml or not xhtml:find(workspace_chapter_marker(chapter),1,true)
        or not xhtml:find(full_style_link(style),1,true) or digest~=Crypto.sha256_hex(xhtml) then return end
    local source
    if receipt then
        source=PositionSource.resolve({workspace=workspace,receipt=receipt},workspace.book_id,
            chapter.chapterUid or chapter.chapterId,retain_source)
        if not source then return end
    end
    local valid,names=verify_checkpoint_resources(workspace,checkpoint,checks)
    if valid then return checkpoint,names,source,xhtml end
end

function Content.full_download_chapter_exists(workspace, chapter, chapter_index, expected_version, require_web_images)
    return verified_download_chapter(workspace,chapter,chapter_index,expected_version,require_web_images)~=nil
end

-- Repair is permitted only for resources named by this chapter's intact,
-- version-matching native checkpoint and its content-addressed receipt.
local function full_native_checkpoint(workspace,chapter,chapter_index,expected_version)
    local checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,chapter_index))}
    local uid,length,digest,version,source_book,receipt,style,assets,owner=unpack(checkpoint,1,9)
    if uid~=basename_safe(chapter and chapter.chapterUid or 'unknown') or not style or not assets
        or not workspace.native_owner or owner~=workspace.native_owner
        or source_book~=workspace.book_id or expected_version and expected_version~=0 and version~=expected_version
        or not receipt or not PositionSource.resolve({workspace=workspace,receipt=receipt},
            workspace.book_id,chapter.chapterUid or chapter.chapterId) then return nil end
    local path=checkpoint_payload_path(workspace_chapter_path(workspace,chapter_index),checkpoint[13])
    local file=path and io.open(path,'rb');if not file then return nil end
    local xhtml=file:read('*a');local closed=file:close()
    if not closed or not xhtml or #xhtml~=length or Crypto.sha256_hex(xhtml)~=digest
        or not xhtml:find(workspace_chapter_marker(chapter),1,true)
        or not xhtml:find(full_style_link(style),1,true) then return nil end
    local names=full_asset_receipt_names(workspace,assets)
    if not names then return nil end
    return style,names
end

function Content.full_download_asset_repairable(workspace,chapter,chapter_index,name,expected_version)
    if not native_asset_name(name) then return false end
    local style,names=full_native_checkpoint(workspace,chapter,chapter_index,expected_version)
    if not style then return false end
    for _,item in ipairs(names) do if item==name then return true end end
    return false
end

function Content.full_download_style_repairable(workspace,chapter,chapter_index,digest,expected_version)
    local style=full_native_checkpoint(workspace,chapter,chapter_index,expected_version)
    return style~=nil and style==digest
end

local function read_chapter_text(path)
    if not path then return nil, "chapter workspace is missing" end
    local file, err = io.open(path, "rb")
    if not file then return nil, err end
    local xhtml, read_err = file:read("*a")
    file:close()
    return xhtml, read_err
end

function Content.load_full_download_chapter(workspace, chapter, chapter_index)
    return read_chapter_text(Content.full_download_chapter_path(workspace, chapter, chapter_index))
end

atomic_write = function(path, data, durable)
    local tmp_path = path .. ".part"
    local file, err = io.open(tmp_path, "wb")
    if not file then return nil, err end
    local ok, write_err = file:write(data)
    local synced, sync_err = true, nil
    if ok and durable then
        synced, sync_err = file:flush()
        if synced then synced, sync_err = sync_open_file(file) end
    end
    local closed, close_err = file:close()
    if not ok or not synced or not closed then
        pcall(os.remove, tmp_path)
        return nil, write_err or sync_err or close_err
    end
    local renamed, rename_err = os.rename(tmp_path, path)
    if not renamed then
        pcall(os.remove, tmp_path)
        return nil, rename_err
    end
    if durable then return sync_directory(parent_dir(path)) end
    return true
end

-- A receipt names the committed slot. Write the other slot first and leave
-- the previous one intact until the new receipt's rename is on disk.
local function publish_checkpoint_payload(path, bytes, receipt_path, receipt, previous_path)
    if previous_path then
        -- A previous attempt may have renamed the receipt but failed to sync
        -- its directory. Make that choice durable before reusing either slot.
        local ok, err = sync_directory(parent_dir(receipt_path))
        if not ok then return nil, err end
    end
    local ok, err = atomic_write(path, bytes, true)
    if not ok then return nil, err end
    ok, err = atomic_write(receipt_path, receipt, true)
    if ok and previous_path then os.remove(previous_path) end
    return ok, err
end

function Content.stage_download_chapter_text(workspace, chapter_index, xhtml)
    local path = workspace_chapter_path(workspace, chapter_index)
    if not path then return nil, "chapter workspace is missing" end
    if type(xhtml) ~= "string" or xhtml == "" then return nil, "chapter text is missing" end
    return atomic_write(path, xhtml)
end

function Content.load_download_chapter_text(workspace, chapter_index)
    local xhtml, err = read_chapter_text(workspace_chapter_path(workspace, chapter_index))
    if not xhtml or xhtml == "" then return nil, err or "chapter text is missing" end
    return xhtml
end

function Content.stage_full_download_style(workspace,css,repair_style)
    if type(css)~='string' or #css>MAX_FULL_STYLE_BYTES then error('invalid chapter stylesheet',0) end
    local style=Crypto.sha256_hex(css)
    local style_path=full_style_path(workspace,style)
    if not style_path then error('missing chapter stylesheet directory',0) end
    local got_lfs,lfs=pcall(require,'libs/libkoreader-lfs')
    if not got_lfs then got_lfs,lfs=pcall(require,'lfs') end
    if got_lfs and lfs.symlinkattributes then
        local parent=lfs.symlinkattributes(workspace.style_dir,'mode')
        local target=lfs.symlinkattributes(style_path,'mode')
        local part=lfs.symlinkattributes(style_path..'.part','mode')
        if parent~='directory' or target and target~='file'
            or part and (part~='file' or not os.remove(style_path..'.part')) then
            error('invalid chapter stylesheet path',0)
        end
    end
    local existing=io.open(style_path,'rb')
    if existing then
        existing:close()
        if not full_style_valid(workspace,style) then
            local checked,allowed=false,false
            if type(repair_style)=='function' then checked,allowed=pcall(repair_style,style) end
            if not checked or allowed~=true then error('invalid chapter stylesheet',0) end
            local saved,save_err=atomic_write(style_path,css)
            if not saved then error(save_err or 'could not repair stylesheet',0) end
        end
    else
        local saved,save_err=atomic_write(style_path,css)
        if not saved then error(save_err or 'could not checkpoint stylesheet',0) end
    end
    return style
end

function Content.stage_full_download_assets(workspace,assets)
    if type(assets)~='table' or #assets>2048 then error('invalid chapter assets',0) end
    local names,seen={},{}
    local count=0
    for key in pairs(assets) do
        if type(key)~='number' or key%1~=0 or key<1 or key>#assets then error('invalid chapter assets',0) end
        count=count+1
    end
    if count~=#assets then error('invalid chapter assets',0) end
    for _,asset in ipairs(assets) do
        local name=type(asset)=='table' and type(asset.href)=='string' and asset.href:match('^images/([^/]+)$')
        local digest=native_asset_name(name)
        local extension=name and name:match('%.([a-z]+)$')
        local mime=NATIVE_IMAGE_MIME[extension]
        if not digest or asset.path~=workspace.asset_dir..'/'..name or asset.media_type~=mime then
            error('invalid chapter assets',0)
        end
        if not seen[name] then seen[name]=true;names[#names+1]=name end
    end
    table.sort(names)
    local raw=table.concat(names,'\n')..(#names>0 and '\n' or '')
    local digest=Crypto.sha256_hex(raw)
    local path=full_asset_receipt_path(workspace,digest)
    if not path then error('missing chapter asset receipt directory',0) end
    local got_lfs,lfs=pcall(require,'libs/libkoreader-lfs')
    if not got_lfs then got_lfs,lfs=pcall(require,'lfs') end
    if got_lfs and lfs.symlinkattributes then
        local parent=lfs.symlinkattributes(workspace.asset_receipt_dir,'mode')
        local target=lfs.symlinkattributes(path,'mode')
        local part=lfs.symlinkattributes(path..'.part','mode')
        if parent~='directory' or target and target~='file'
            or part and (part~='file' or not os.remove(path..'.part')) then
            error('invalid chapter asset receipt path',0)
        end
    end
    local existing=io.open(path,'rb')
    if existing then
        local prior,read_error=existing:read(200001);local closed=existing:close()
        if not closed or read_error then error('invalid chapter asset receipt',0) end
        if (prior or '')~=raw then
            local saved,save_err=atomic_write(path,raw)
            if not saved then error(save_err or 'could not repair chapter asset receipt',0) end
        end
    else
        local saved,save_err=atomic_write(path,raw)
        if not saved then error(save_err or 'could not checkpoint chapter assets',0) end
    end
    if not full_assets_valid(workspace,digest) then error('invalid chapter assets',0) end
    return digest
end

local function full_download_chapter_xhtml(chapter, chapter_index, xhtml, style)
    local title = chapter and chapter.title
        or ("Chapter " .. tostring(chapter and chapter.chapterUid or chapter_index))
    return [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
]] .. workspace_chapter_marker(chapter) .. [[
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
<title>]] .. xml_escape(title) .. [[</title>
<link rel="stylesheet" type="text/css" href="]] .. (style and full_style_href(style) or '../style.css') .. [["/>
</head>
<body>
]] .. body_fragment(xhtml) .. [[
</body>
</html>]]
end

local function sync_checkpoint_dependencies(workspace, files)
    if workspace.slot then files[#files+1]=Content.download_catalog_path(workspace) end
    if workspace.selection then files[#files+1]=workspace.path..'/selection' end
    local directories={}
    for _,file in ipairs(files) do
        local ok,err=sync_file(file)
        if not ok then return nil,err end
        local directory=parent_dir(file)
        if directory~=workspace.path then directories[directory]=true end
    end
    for directory in pairs(directories) do
        local ok,err=sync_directory(directory)
        if not ok then return nil,err end
    end
    -- Persist the workspace and its ancestors through the book cache root,
    -- including the extra parent used for account-scoped download slots.
    local directory=workspace.path
    for _=1,workspace.slot and 4 or 3 do
        if not directory or directory=='' then break end
        local ok,err=sync_directory(directory)
        if not ok then return nil,err end
        directory=parent_dir(directory)
    end
    return true
end

function Content.save_full_download_chapter(workspace, chapter, chapter_index, xhtml, source_version, position_receipt, style, assets, web_images)
    local base_path = workspace_chapter_path(workspace, chapter_index)
    local checkpoint_path = Content.full_download_checkpoint_path(workspace, chapter, chapter_index)
    if not base_path or not checkpoint_path then return nil, "missing full-book workspace" end
    if position_receipt and (type(position_receipt) ~= "string" or #position_receipt ~= 64
        or not position_receipt:match("^[0-9a-f]+$")) then position_error(false) end
    if (style~=nil)~=(assets~=nil) then error('invalid chapter resources',0) end
    local files,image_names={}
    if style then
        if not workspace.native_owner or not position_receipt or not full_style_valid(workspace,style) then
            error('invalid chapter resources',0)
        end
        local valid
        valid,image_names=full_assets_valid(workspace,assets)
        if not valid then error('invalid chapter resources',0) end
        files[#files+1]=full_style_path(workspace,style)
        files[#files+1]=full_asset_receipt_path(workspace,assets)
    elseif web_images then
        if not workspace.native_owner then error('invalid web chapter images',0) end
        local valid,receipt_path
        valid,image_names,receipt_path=require('weread.lib.web_image_receipt').verify(workspace,web_images)
        if not valid then error('invalid web chapter images',0) end
        files[#files+1]=receipt_path
    end
    if style and web_images then error('invalid web chapter images',0) end
    for _,name in ipairs(image_names or {}) do files[#files+1]=workspace.asset_dir..'/'..name end
    if position_receipt then
        local source,_,receipt_path=PositionSource.resolve({workspace=workspace,receipt=position_receipt},
            workspace.book_id,chapter.chapterUid or chapter.chapterId)
        if not source then position_error(true) end
        files[#files+1]=source.path
        files[#files+1]=receipt_path
    end
    local synced,sync_err=sync_checkpoint_dependencies(workspace,files)
    if not synced then error(sync_err or 'could not synchronize chapter dependencies',0) end
    local chapter_xhtml = full_download_chapter_xhtml(chapter, chapter_index, xhtml, style)
    local previous={read_full_download_checkpoint(checkpoint_path)}
    local alternate=previous[1]~=nil and not previous[13]
    local path=checkpoint_payload_path(base_path,alternate)
    local checkpoint = table.concat({
        "uid=" .. basename_safe(chapter and chapter.chapterUid or "unknown"),
        "length=" .. tostring(#chapter_xhtml),
        "sha256=" .. Crypto.sha256_hex(chapter_xhtml),
        "source_version=" .. tostring(FileIdentity.version(source_version)),
        "source_book=" .. tostring(workspace.book_id or ""),
    }, "\n") .. "\n" .. (position_receipt and "position_receipt=" .. position_receipt .. "\n" or "")
        .. (style and 'style_sha256='..style..'\n' or '')
        .. (assets and 'assets_sha256='..assets..'\n' or '')
        .. (style and 'native_owner_sha256='..workspace.native_owner..'\n' or '')
        .. (web_images and 'web_images_digest='..web_images..'\nweb_owner_sha256='..workspace.native_owner..'\n' or '')
        .. (workspace.checkpoint_scope and 'download_scope='..workspace.checkpoint_scope..'\n' or '')
        .. (alternate and 'body_slot=1\n' or '')
    local old_path=previous[1] and checkpoint_payload_path(base_path,previous[13])
    local ok, err = publish_checkpoint_payload(path, chapter_xhtml, checkpoint_path, checkpoint, old_path)
    if not ok then error(err or "could not checkpoint chapter") end
    return path
end

function Content.reset_full_download_rendered_text(workspace)
    if not workspace or not workspace.rendered_text_dir then
        error("missing full-book rendered workspace")
    end
    local ok, err = remove_tree(workspace.rendered_text_dir)
    if not ok then error(err or "could not reset rendered chapter workspace") end
    make_path(workspace.rendered_text_dir)
    return true
end

function Content.save_full_download_rendered_chapter(workspace, chapter, chapter_index, xhtml)
    local path = Content.full_download_rendered_chapter_path(workspace, chapter, chapter_index)
    if not path then error("missing full-book rendered workspace") end
    local checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,chapter_index))}
    local style=checkpoint[7]
    -- The checkpoint and its resources are verified before rendering and
    -- again in the packaging worker. Avoid hashing image files on the UI thread.
    if not checkpoint[1] then position_error(false) end
    local ok, err = atomic_write(path, full_download_chapter_xhtml(chapter, chapter_index, xhtml, style))
    if not ok then error(err or "could not save rendered chapter") end
    return path
end

local function file_matches(path, expected)
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if ok and lfs.symlinkattributes and lfs.symlinkattributes(path,'mode')~='file' then return false end
    local file=io.open(path,"rb")
    if not file then return false end
    local bytes,err=file:read(#expected+1)
    return file:close() and not err and (bytes or "")==expected
end

local function full_download_css_receipt(path)
    local record=read_bounded_resource(path,143)
    if not record then return nil end
    local body,slot=record:gsub('\nstyle_slot=1\n$','\n')
    local digest,scope=body:match('^([0-9a-f]+)\n([0-9a-f]+)\n$')
    digest=digest or body:match('^([0-9a-f]+)\n$')
    if digest and #digest==64 and (not scope or #scope==64) then return digest,scope,slot==1 end
end

function Content.save_full_download_css(workspace, css)
    if not workspace or not workspace.path then return nil end
    css = css or ""
    if type(css) ~= "string" or #css > MAX_FULL_STYLE_BYTES then error("invalid book stylesheet") end
    local base_path=workspace.path.."/style.css"
    local receipt_path=workspace.path.."/style.sha256"
    local previous,_,old_slot=full_download_css_receipt(receipt_path)
    local old_path=checkpoint_payload_path(base_path,old_slot)
    local unchanged=file_matches(old_path,css)
    local alternate=old_slot
    if not unchanged then alternate=previous~=nil and not old_slot end
    local scope = workspace.checkpoint_scope
    local receipt=Crypto.sha256_hex(css).."\n"..(scope and scope.."\n" or "")..(alternate and "style_slot=1\n" or "")
    if unchanged then
        local ok,err=sync_file(old_path)
        if not ok then error(err or "could not synchronize stylesheet",0) end
        if file_matches(receipt_path,receipt) then
            ok,err=sync_file(receipt_path)
            if ok then ok,err=sync_directory(workspace.path) end
        else
            ok,err=atomic_write(receipt_path,receipt,true)
        end
        if not ok then error(err or "could not checkpoint stylesheet digest") end
    else
        local ok,err=publish_checkpoint_payload(checkpoint_payload_path(base_path,alternate),css,receipt_path,receipt,previous and old_path)
        if not ok then error(err or "could not checkpoint stylesheet") end
    end
    return true
end

function Content.load_full_download_css(workspace)
    local path = workspace and workspace.path
    if not path then return nil end
    local digest,scope,alternate=full_download_css_receipt(path .. "/style.sha256")
    if not digest or workspace.offline_version ~= nil and (not scope or scope ~= workspace.checkpoint_scope) then return nil end
    local css=read_bounded_resource(checkpoint_payload_path(path .. "/style.css",alternate),MAX_FULL_STYLE_BYTES)
    if css and Crypto.sha256_hex(css)==digest then return css end
end

function Content.full_download_completed_chapters(workspace, chapters, expected_version, require_web_images, require_styles, skip_uids, current)
    local completed = {}
    local checks=resource_checks(workspace)
    local shared_css_valid=not require_styles or Content.load_full_download_css(workspace)~=nil
    for offset,chapter_index in ipairs(Content.full_download_checkpoint_indices(workspace,chapters,current)) do
        if current and offset%32==1 and not current() then return {} end
        local chapter=chapters[chapter_index]
        if not skip_uids or not skip_uids[chapter.chapterUid] then
            local receipt=verified_download_chapter(workspace,chapter,chapter_index,expected_version,require_web_images,checks)
            if receipt and (shared_css_valid or receipt[7]) then
                completed[chapter_index] = true
            end
        end
    end
    return completed
end

-- Preview one task without opening chapter bodies. The reader validates the
-- content digest, source and all resources again for the selected chapter.
function Content.preview_download_chapters(workspace, chapters, skip_uids, current)
    if workspace.offline_version==nil or not workspace.checkpoint_scope then return {} end
    local fs=require('libs/libkoreader-lfs')
    local rows,shared_style={},nil
    for offset,index in ipairs(Content.full_download_checkpoint_indices(workspace,chapters,current)) do
        if offset%32==1 and not current() then return {} end
        local chapter=chapters[index]
        if not (skip_uids and skip_uids[chapter.chapterUid]) then
            local receipt=Content.full_download_checkpoint_path(workspace,chapter,index)
            local checkpoint=fs.symlinkattributes(receipt,'mode')=='file'
                and matching_download_checkpoint(workspace,chapter,receipt)
            local body=checkpoint and fs.symlinkattributes(checkpoint_payload_path(workspace_chapter_path(workspace,index),checkpoint[13]))
            if body and body.mode=='file' and body.size==checkpoint[2] and #checkpoint[3]==64
                and (not checkpoint[9] or checkpoint[9]==workspace.native_owner)
                and (not checkpoint[11] or checkpoint[11]==workspace.native_owner) then
                local style=full_style_path(workspace,checkpoint[7])
                if not style and shared_style==nil then shared_style=Content.load_full_download_css(workspace)~=nil end
                if style and fs.symlinkattributes(style,'mode')=='file' or not style and shared_style then
                    rows[#rows+1]={index=index,uid=chapter.chapterUid,text=chapter.title}
                end
            end
        end
    end
    return rows
end

-- Build a standalone copy from the original, verified checkpoint. The
-- rendered-text files belong to final batch packaging and need not exist yet.
function Content.load_completed_download_chapter(workspace, chapter, index, shared_css, retain_source)
    if workspace.offline_version==nil then return end
    local checkpoint,names,resolved,xhtml=verified_download_chapter(workspace,chapter,index,nil,nil,nil,retain_source)
    if not checkpoint then return end
    local style=checkpoint[7]
    local css=shared_css
    if style then
        css=read_bounded_resource(full_style_path(workspace,style),MAX_FULL_STYLE_BYTES)
        if not css or Crypto.sha256_hex(css)~=style then return end
    end
    if css==nil then return end
    local assets={}
    for _,name in ipairs(names or {}) do
        local path=workspace.asset_dir..'/'..name
        local _,media_type=media_type_for_file(path)
        if not media_type or not media_type:match('^image/') then return end
        assets[#assets+1]={href='images/'..name,image_file=path,media_type=media_type}
    end
    local source=checkpoint[6] and {workspace=workspace,receipt=checkpoint[6]}
    return xhtml,assets,css,source,resolved
end

function Content.load_selected_download_chapter(workspace, chapter, index)
    local checkpoint,names
    if workspace.offline_version~=nil then
        checkpoint,names=verified_download_chapter(workspace,chapter,index)
    else
        checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,index))}
        local valid
        valid,names=verify_checkpoint_resources(workspace,checkpoint)
        if not valid then position_error(false) end
    end
    if not checkpoint or checkpoint[1]~=basename_safe(chapter and chapter.chapterUid or "unknown") then position_error(false) end
    local text=read_rendered_chapter(workspace,chapter,index,checkpoint[7])
    if not text then position_error(false) end
    local assets = {}
    if checkpoint[10] then
        for _, name in ipairs(names) do
            local path = workspace.asset_dir .. "/" .. name
            local _, media_type = media_type_for_file(path)
            if not media_type or not media_type:match("^image/") then position_error(false) end
            assets[#assets + 1] = { href = "images/" .. name, media_type = media_type, path = path }
        end
    end
    local source = checkpoint[6] and { workspace = workspace, receipt = checkpoint[6] }
    return text, assets, source, checkpoint[4]
end

function Content.full_download_workspace_assets(workspace, chapters, css)
    local assets = {}
    if not workspace or not workspace.asset_dir then return assets end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if not ok_lfs or not lfs or lfs.attributes(workspace.asset_dir, "mode") ~= "directory" then return assets end
    local referenced,old_web,web_filter,native_filter
    if chapters then
        referenced = {}
        old_web={}
        web_filter=true
        native_filter=true
        local web=require('weread.lib.web_image_receipt')
        local receipt_dir=workspace.web_asset_receipt_dir
        local receipt_mode=receipt_dir and (lfs.symlinkattributes and lfs.symlinkattributes(receipt_dir,'mode')
            or lfs.attributes(receipt_dir,'mode'))
        if receipt_mode~='directory' then web_filter=false
        else
            local count=0
            for entry in lfs.dir(receipt_dir) do
                local digest=entry:match('^images%-([0-9a-f]+)%.txt$')
                if digest and #digest==64 then
                    local valid,names=web.names(workspace,digest)
                    if valid then
                        for _,name in ipairs(names) do
                            if not old_web[name] then old_web[name]=true;count=count+1 end
                        end
                    end
                end
                if count>512 then break end
            end
            -- Bound scanning work; preserving old images is preferable to
            -- guessing when a book has an unusually large resource set.
            if count>512 then web_filter=false end
        end
        local rendered_paths={}
        for index,chapter in ipairs(chapters) do
            local checkpoint={read_full_download_checkpoint(Content.full_download_checkpoint_path(workspace,chapter,index))}
            if not checkpoint[1] then position_error(false) end
            if checkpoint[7] then
                local names=full_asset_receipt_names(workspace,checkpoint[8])
                if not names then position_error(false) end
                for _,name in ipairs(names) do referenced[name]=true end
            elseif checkpoint[10] then
                if checkpoint[11]~=workspace.native_owner then position_error(false) end
                local valid,names=web.names(workspace,checkpoint[10])
                if not valid then position_error(false) end
                for _,name in ipairs(names) do referenced[name]=true end
            else
                -- Legacy Web checkpoints have no complete image list.
                web_filter=false
                native_filter=false
            end
            rendered_paths[#rendered_paths+1]=Content.full_download_rendered_chapter_path(workspace,chapter,index)
        end
        -- Web image names can happen to look like native content-addressed
        -- names. Keep referenced resources, including legacy raw links.
        local function collect_names(value)
            value=value or ''
            for name in value:gmatch('eink%-[0-9a-f]+%.[a-z]+') do
                if native_asset_name(name) then referenced[name]=true end
            end
            if not web_filter and not native_filter then return end
            -- CSS escapes and numeric/unknown entities can spell a path in
            -- many forms. Retain the old files when their meaning is unclear.
            local lower=value:lower()
            if value:find('\\',1,true) or value:find('&#',1,true)
                or lower:find('@import',1,true) or lower:find('data:',1,true) or lower:find('var(',1,true) then
                web_filter=false;native_filter=false;return
            end
            local entities={amp='&',quot='"',apos="'",lt='<',gt='>'}
            -- Decode once: an encoded literal such as &amp;quot; must not
            -- become a quote after two successive substitutions.
            local decoded=value:gsub('&([%a][%w]*);',function(entity)
                return entities[entity] or '&'..entity..';'
            end)
            if decoded:find('&[%a][%w]*;') then web_filter=false;native_filter=false;return end
            local unescaped=decoded:gsub('%%(%x%x)',function(hex) return string.char(tonumber(hex,16)) end)
            for name in unescaped:gmatch('eink%-[0-9a-f]+%.[a-z]+') do
                if native_asset_name(name) then referenced[name]=true end
            end
            if web_filter then
                for name in pairs(old_web) do
                    if not referenced[name] and (value:find(name,1,true) or decoded:find(name,1,true)
                        or unescaped:find(name,1,true)) then referenced[name]=true end
                end
            end
        end
        collect_names(css)
        for _,path in ipairs(rendered_paths) do
            local file=io.open(path,'rb')
            if not file then position_error(false) end
            local tail=''
            while true do
                local chunk,read_error=file:read(65536)
                if read_error then file:close();position_error(false) end
                if not chunk then break end
                local text=tail..chunk
                collect_names(text)
                -- XML entities can expand a 255-byte filename sixfold.
                tail=text:sub(-2048)
            end
            if not file:close() then position_error(false) end
        end
    end
    local excluded=false
    for name in lfs.dir(workspace.asset_dir) do
        if name ~= "." and name ~= ".." then
            local path = workspace.asset_dir .. "/" .. name
            if referenced and not referenced[name] and (native_filter and native_asset_name(name) or web_filter and old_web[name]) then
                excluded=true
            elseif lfs.attributes(path, "mode") == "file" then
                local _, media_type = media_type_for_file(path)
                if media_type and media_type:match("^image/") then
                    table.insert(assets, {
                        href = "images/" .. name,
                        media_type = media_type,
                        path = path,
                    })
                end
            end
        end
    end
    table.sort(assets, function(a, b) return a.href < b.href end)
    if excluded and #assets>0 then
        -- The archive writer walks a whole directory. Stage only the selected
        -- images; links avoid copying large books on filesystems that allow it.
        local stage=workspace.path..'/package-images'
        local mode=lfs.symlinkattributes and lfs.symlinkattributes(stage,'mode') or lfs.attributes(stage,'mode')
        if mode then
            if mode~='directory' then error('invalid package image directory',0) end
            local removed,err=remove_tree(stage)
            if not removed then error(err or 'could not reset package image directory',0) end
        end
        make_path(stage)
        for _,asset in ipairs(assets) do
            local name=basename(asset.href)
            local target=stage..'/'..name
            if lfs.symlinkattributes and lfs.symlinkattributes(asset.path,'mode')~='file' then
                error('invalid package image',0)
            end
            local linked=type(lfs.link)=='function' and lfs.link(asset.path,target)
            if not linked then
                local source=assert(io.open(asset.path,'rb'))
                local output=io.open(target,'wb')
                if not output then source:close();error('could not stage package image',0) end
                local ok=true
                while ok do
                    local chunk,read_error=source:read(65536)
                    if read_error then ok=false;break end
                    if not chunk then break end
                    ok=output:write(chunk)~=nil
                end
                local source_closed=source:close()
                local output_closed=output:close()
                if not ok or not source_closed or not output_closed then error('could not stage package image',0) end
            end
        end
        assets.__archive_dir=stage
    end
    return assets
end

function Content.full_download_workspace_used_asset_names(workspace)
    local used = {}
    for _, asset in ipairs(Content.full_download_workspace_assets(workspace)) do
        local name = basename(asset.href)
        if name ~= "" then used[name] = true end
    end
    -- Reserve damaged or non-image files too: another source must not reuse
    -- their names while a resumable native checkpoint may still reference them.
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if ok and workspace and workspace.asset_dir and lfs.attributes(workspace.asset_dir,'mode')=='directory' then
        for name in lfs.dir(workspace.asset_dir) do
            if name~='.' and name~='..' then used[name]=true end
        end
    end
    return used
end

function Content.create_download_workspace(settings, book, stage_chapter_text)
    local book_id = book.book_id or book.bookId
    local book_dir = Content.book_resolved_dir(settings, book_id, book)
    make_path(book_dir)
    book.cache_dir = book_dir
    local workspace = string.format("%s/.weread-download-%d-%d",
        book_dir, os.time(), math.random(100000, 999999))
    local incoming_dir = workspace .. "/incoming"
    local asset_dir = workspace .. "/images"
    make_path(incoming_dir)
    make_path(asset_dir)
    local text_dir = stage_chapter_text and workspace .. "/text" or nil
    if text_dir then make_path(text_dir) end
    return {
        path = workspace,
        incoming_dir = incoming_dir,
        asset_dir = asset_dir,
        text_dir = text_dir,
    }
end

function Content.cleanup_download_workspace(workspace, durable)
    local path = type(workspace) == "table" and workspace.path or workspace
    if not path then return true end
    local ok, err = remove_tree(path)
    if ok and durable then
        local fs = require("libs/libkoreader-lfs")
        local directory = parent_dir(path)
        local remaining, _, stat_error = fs.symlinkattributes(path, "mode")
        if remaining or stat_error ~= ENOENT then
            ok, err = nil, "download workspace still exists"
        else
            local mode, _, parent_error = fs.symlinkattributes(directory, "mode")
            if not mode and parent_error == ENOENT and scoped_workspace(path) then
                -- An empty scope directory is removed along with its last job.
                directory = parent_dir(directory)
                mode = fs.symlinkattributes(directory, "mode")
            end
            if mode == "directory" then
                ok, err = sync_directory(directory)
            else
                ok, err = nil, "download workspace parent is unavailable"
            end
        end
    end
    if not ok then
        logger.warn("download workspace cleanup failed:", tostring(err))
    end
    return ok, err
end

function Content.cleanup_stale_downloads(settings)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then ok_lfs, lfs = pcall(require, "lfs") end
    if not ok_lfs or not lfs then return 0 end
    local dirs = {}
    local indexes = type(settings.get_book_indexes) == "function" and settings:get_book_indexes()
    for book_id, book in pairs(indexes or settings:get("books", {}) or {}) do
        local dir = Content.book_resolved_dir(settings, book_id, book)
        dirs[dir] = true
    end
    local removed = 0
    for dir in pairs(dirs) do
        if lfs.attributes(dir, "mode") == "directory" then
            for name in lfs.dir(dir) do
                if name:match("^%.weread%-download%-%d+%-%d+$") then
                    local cleaned = remove_tree(dir .. "/" .. name)
                    if cleaned then removed = removed + 1 end
                elseif name:match("%.epub%.part$") then
                    if os.remove(dir .. "/" .. name) then removed = removed + 1 end
                elseif name:match("%.epub%.weread%-backup$") then
                    local backup = dir .. "/" .. name
                    local final = backup:gsub("%.weread%-backup$", "")
                    local current = io.open(final, "rb")
                    if current then
                        current:close()
                        if os.remove(backup) then removed = removed + 1 end
                    elseif os.rename(backup, final) then
                        removed = removed + 1
                    end
                end
            end
        end
    end
    return removed
end

local function commit_file(part_path, path)
    local renamed, rename_err = os.rename(part_path, path)
    if renamed then return true end
    local old = io.open(path, "rb")
    if not old then return nil, rename_err end
    old:close()
    local backup = path .. ".weread-backup"
    pcall(os.remove, backup)
    local backed_up, backup_err = os.rename(path, backup)
    if not backed_up then return nil, backup_err or rename_err end
    renamed, rename_err = os.rename(part_path, path)
    if not renamed then
        os.rename(backup, path)
        return nil, rename_err
    end
    pcall(os.remove, backup)
    return true
end

local function write_standard_epub_part(part_path,entries)
    local Archiver = require("ffi/archiver")
    local archive = Archiver.Writer:new{}
    if not archive:open(part_path, "epub") then
        error("failed to open archive for writing: " .. tostring(archive.err))
    end
    local mtime = os.time()
    local ok, err = xpcall(function()
        assert(archive:setZipCompression("store"), archive.err)
        local mimetype_data = "application/epub+zip"
        for _, entry in ipairs(entries) do
            if entry.name == "mimetype" then
                mimetype_data = entry.data
                break
            end
        end
        assert(archive:addFileFromMemory("mimetype", mimetype_data, mtime), archive.err)
        assert(archive:setZipCompression("deflate"), archive.err)
        for _, entry in ipairs(entries) do
            if entry.name ~= "mimetype" then
                local added
                if entry.path then
                    added = archive:addPath(
                        entry.name, entry.path, entry.recursive == true, mtime)
                    -- KOReader's current Writer:addPath() returns false after
                    -- a successful walk because its terminal status is EOF,
                    -- while leaving err unset. A real libarchive failure sets
                    -- err, so accept only this error-free EOF case.
                    if not added and archive.err == nil then added = true end
                else
                    added = archive:addFileFromMemory(entry.name, entry.data or "", mtime)
                end
                assert(added, archive.err or ("failed to add " .. entry.name))
            end
        end
    end, debug.traceback)
    local closed, close_result = pcall(archive.close, archive)
    if not ok or not closed or close_result == false then
        pcall(os.remove, part_path)
        error(err or (not closed and close_result) or "failed to close EPUB", 0)
    end
end

local function write_illustrated_chapter_part(part_path,entries)
    local maximum=require('weread.lib.source_archive').MAX_FILE_BYTES
    local lease=assert(require('weread.lib.file_lease').open(part_path,{create=true,exclusive=true}))
    local writer
    local ok=pcall(function()
        writer=require('weread.lib.epub_export_writer').new(lease.fd)
        for _,entry in ipairs(entries) do
            if entry.image_file then
                writer:add_file(entry.name,entry.image_file,maximum,true)
            elseif entry.path then
                writer:add_file(entry.name,entry.path,PositionSource.MAX_BYTES)
            else
                writer:add(entry.name,entry.data,#entry.data,entry.name=='mimetype' or entry.store==true)
            end
        end
    end)
    local closed=not writer or writer:close()
    local owned=lease:owns()
    if owned and (not ok or not closed) then os.remove(part_path) end
    lease:release()
    if not ok or not closed or not owned then error('could not write saved chapter EPUB',0) end
end

local function write_epub(path, entries, output, before_commit, durable, bind_archive)
    if output then
        -- KOReader's optional hash-based sidecars sample the beginning of the
        -- EPUB. Give each independently published translation copy its own
        -- nonce inside that sample, even if the text itself did not change.
        local random=io.open('/dev/urandom','rb')
        local nonce=random and random:read(16)
        if random then random:close() end
        if not nonce or #nonce~=16 then error('translation_fetch/package_failed',0) end
        table.insert(entries,2,{name='META-INF/weread-translation-copy-id.txt',data=Crypto.sha256_hex(nonce),store=true})
        local writer=require('weread.lib.epub_export_writer').new(output.fd)
        local ok=pcall(function()
            for _,entry in ipairs(entries) do
                if entry.path or type(entry.data)~='string' then error('translation_fetch/package_failed',0) end
                writer:add(entry.name,entry.data,#entry.data,entry.name=='mimetype' or entry.store==true)
            end
        end)
        local closed=writer:close()
        if not ok or not closed or not output:sync() then error('translation_fetch/package_failed',0) end
        return
    end
    local part_path=path..'.part'
    pcall(os.remove,part_path)
    if entries.illustrated_chapter then write_illustrated_chapter_part(part_path,entries)
    else write_standard_epub_part(part_path,entries) end
    if durable then
        -- KOReader's archiver does not return libarchive's close status.
        -- Check the completed ZIP directory before replacing a readable copy.
        local readable = require("weread.lib.source_archive").epub_container_readable(part_path)
        local synced, sync_err
        if readable then synced, sync_err = sync_file(part_path) end
        if not synced then
            pcall(os.remove, part_path)
            error(sync_err or "could not verify completed EPUB", 0)
        end
    end
    local cache_path=bind_archive and require('weread.lib.chapter_cache_path')
    local part_stamp=cache_path and cache_path.file_stamp(part_path)
    if cache_path and not part_stamp then
        pcall(os.remove,part_path)
        error('chapter_cache/conflict',0)
    end
    if before_commit then
        local allowed,reason=pcall(before_commit,path)
        if not allowed or reason~=true then
            pcall(os.remove,part_path)
            error(allowed and 'chapter_prefetch/session_changed' or reason,0)
        end
    end
    if cache_path and cache_path.file_stamp(part_path)~=part_stamp then
        error('chapter_cache/conflict',0)
    end
    local committed, commit_err = commit_file(part_path, path)
    if not committed then
        pcall(os.remove, part_path)
        error(commit_err or "failed to commit EPUB", 0)
    end
    if durable then
        local synced, sync_err = sync_directory(parent_dir(path))
        if not synced then error(sync_err, 0) end
    end
    if cache_path then
        local stamp=cache_path.published_stamp(path,part_stamp)
        if not stamp then error('chapter_cache/conflict',0) end
        return stamp
    end
end

local function append_asset_entries(entries, assets)
    local disk_dir
    for _, asset in ipairs(assets or {}) do
        if asset.path then
            local parent = asset.path:match("^(.*)/[^/]+$")
            if not parent then
                error("invalid file-backed asset path: " .. tostring(asset.path))
            end
            if disk_dir and disk_dir ~= parent then
                error("file-backed EPUB assets must share one directory")
            end
            disk_dir = parent
        else
            if asset.image_file then entries.illustrated_chapter=true end
            table.insert(entries, {
                name = "OEBPS/" .. asset.href,
                data = asset.data,
                image_file = asset.image_file,
                store = asset.store,
            })
        end
    end
    if disk_dir then
        -- KOReader's libarchive wrapper is reliable for a directory tree, but
        -- some Kindle builds fail when addPath is given an individual file.
        -- All disk-backed images are staged together, so stream the directory
        -- into the EPUB with one reader lifecycle.
        table.insert(entries, {
            name = "OEBPS/images",
            path = assets.__archive_dir or disk_dir,
            recursive = true,
        })
    end
end

xml_escape = function(value)
    value = tostring(value or "")
    -- XML 1.0 permits tabs, newlines, and carriage returns from the C0 range,
    -- but rejects the remaining control characters. Book metadata comes from
    -- remote APIs, so remove those bytes before embedding it in the OPF.
    value = value:gsub("[%z\1-\8\11\12\14-\31]", "")
    value = value:gsub("&", "&amp;")
    value = value:gsub("<", "&lt;")
    value = value:gsub(">", "&gt;")
    value = value:gsub("\"", "&quot;")
    return value
end

-- WeRead EPUB chapters may decode to multiple concatenated XHTML documents.
-- The first <body> is often a title shell; main content lives in later bodies.
body_fragment = function(xhtml)
    xhtml = tostring(xhtml or "")
    local bodies = {}
    local remaining = xhtml
    while remaining ~= "" do
        local body_start = remaining:find("<body", 1, true)
        if not body_start then
            break
        end
        local body_open_end = remaining:find(">", body_start, true)
        if not body_open_end then
            break
        end
        local body_close = remaining:find("</body>", body_open_end, true)
        if not body_close then
            bodies[#bodies + 1] = remaining:sub(body_open_end + 1)
            break
        end
        bodies[#bodies + 1] = remaining:sub(body_open_end + 1, body_close - 1)
        remaining = remaining:sub(body_close + 7)
    end
    if #bodies > 0 then
        return table.concat(bodies, "\n")
    end
    xhtml = xhtml:gsub("<%?xml.-%?>", "")
    xhtml = xhtml:gsub("<!DOCTYPE.-%>", "")
    return xhtml
end

local function checked_body(response_text)
    if not response_text or #response_text <= 32 then
        return ""
    end
    local expected = response_text:sub(1, 32)
    local body = response_text:sub(33)
    local actual = Crypto.md5_hex(body):upper()
    if actual ~= expected then
        error("Shard MD5 mismatch")
    end
    return body
end

function Content.decode_content_shards(e0, e1, e3)
    local body = checked_body(e0) .. checked_body(e1) .. checked_body(e3)
    return ChapterDecode.decode_payload(body)
end

function Content.decode_content_shard(e0)
    return ChapterDecode.decode_payload(checked_body(e0))
end

function Content.extract_reader_state(html, json_decode)
    return ReaderState.extract(html, json_decode)
end

function Content.normalize_chapters(payload, book_id)
    local records = payload
    if type(payload) == "table" and payload.data then
        records = payload.data
    end
    if type(records) ~= "table" then
        return {}
    end
    if records.bookId or records.updated then
        records = { records }
    end
    for record_index, record in ipairs(records) do
        if tostring(record.bookId or "") == tostring(book_id) then
            return record.updated or record.chapterInfos or record.chapters or {}
        end
    end
    return {}
end

function Content.first_readable_chapter(chapters)
    for chapter_index, chapter in ipairs(chapters or {}) do
        if tonumber(chapter.wordCount or 0) > 0 and tostring(chapter.title or "") ~= "封面" then
            return chapter
        end
    end
end

function Content.readable_chapters(chapters)
    local out = {}
    for chapter_index, chapter in ipairs(chapters or {}) do
        if tonumber(chapter.wordCount or 0) > 0 and tostring(chapter.title or "") ~= "封面" then
            table.insert(out, chapter)
        end
    end
    return out
end

local function chapter_level(chapter)
    local level = tonumber(chapter and chapter.level or 1) or 1
    if level < 1 then
        level = 1
    elseif level > 6 then
        level = 6
    end
    return level
end

local function build_chapter_tree(chapters, filename_for)
    local root = { children = {} }
    local stack = { root }
    for chapter_index, chapter in ipairs(chapters or {}) do
        local level = chapter_level(chapter)
        if level > #stack then
            level = #stack
        end
        while #stack > level do
            table.remove(stack)
        end
        local parent = stack[#stack] or root
        local node = {
            title = chapter.title or ("Chapter " .. tostring(chapter.chapterUid or chapter_index)),
            href = filename_for(chapter_index, chapter),
            children = {},
        }
        table.insert(parent.children, node)
        stack[level + 1] = node
    end
    return root.children
end

local function build_nav_items(chapters, filename_for)
    local tree = build_chapter_tree(chapters, filename_for)
    local function render(nodes)
        local out = {}
        for node_index, node in ipairs(nodes or {}) do
            table.insert(out, [[<li><a href="]] .. xml_escape(node.href) .. [[">]] .. xml_escape(node.title) .. [[</a>]])
            if node.children and #node.children > 0 then
                table.insert(out, "<ol>")
                table.insert(out, render(node.children))
                table.insert(out, "</ol>")
            end
            table.insert(out, "</li>")
        end
        return table.concat(out, "\n")
    end

    return render(tree)
end

local function build_ncx_points(chapters, filename_for)
    local tree = build_chapter_tree(chapters, filename_for)
    local play_order = 0
    local function render(nodes)
        local out = {}
        for node_index, node in ipairs(nodes or {}) do
            play_order = play_order + 1
            local current_order = play_order
            table.insert(out, [[<navPoint id="navPoint-]] .. tostring(current_order) .. [[" playOrder="]] .. tostring(current_order) .. [[">]])
            table.insert(out, [[<navLabel><text>]] .. xml_escape(node.title) .. [[</text></navLabel>]])
            table.insert(out, [[<content src="]] .. xml_escape(node.href) .. [["/>]])
            if node.children and #node.children > 0 then
                table.insert(out, render(node.children))
            end
            table.insert(out, "</navPoint>")
        end
        return table.concat(out, "\n")
    end
    return render(tree), play_order
end

local function resolve_position_source(reference, book, chapter)
    if not reference then return nil end
    local source = PositionSource.resolve(reference, book.book_id or book.bookId, chapter.chapterUid or chapter.chapterId)
    if not source then position_error(false) end
    return source
end

local function append_position_entries(entries, manifest, source, identity, path, digest, seen)
    local meta = PositionSource.bind(source, identity, path, digest)
    if not meta then position_error(false) end
    for _, name in ipairs({ PositionSource.meta_path(source.chapter_uid), PositionSource.path_meta_path(path) }) do
        entries[#entries + 1] = { name = name, data = meta }
        manifest[#manifest + 1] = '<item id="position-' .. Crypto.sha256_hex(name) .. '" href="'
            .. xml_escape(name:sub(7)) .. '" media-type="text/plain"/>'
    end
    if not seen[source.raw_sha256] then
        seen[source.raw_sha256] = true
        local name = PositionSource.raw_path(source.raw_sha256)
        entries[#entries + 1] = { name = name, path = source.path, data = source.data }
        manifest[#manifest + 1] = '<item id="position-raw-' .. source.raw_sha256 .. '" href="'
            .. xml_escape(name:sub(7)) .. '" media-type="text/plain"/>'
    end
end

function Content.single_chapter_xhtml(book,chapter,xhtml)
    local title = chapter.title or book.title or "WeRead"
    return [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
<title>]] .. xml_escape(title) .. [[</title>
<link rel="stylesheet" type="text/css" href="../style.css"/>
</head>
<body>
]] .. body_fragment(xhtml) .. [[
</body>
</html>]]
end

local function single_chapter_source(book,chapter,xhtml,source_identity,source)
    local rendered=Content.single_chapter_xhtml(book,chapter,xhtml)
    local digest=Crypto.sha256_hex(xhtml)
    local rendered_digest=source and Crypto.sha256_hex(rendered)
    if source then digest=Crypto.sha256_hex(digest..":"..source.capture_id..":"..rendered_digest) end
    local identity=FileIdentity.encode(book,{chapter},source_identity,digest)
    return rendered,identity,rendered_digest
end

function Content.checkpoint_search_snapshot(workspace,book,chapter,index,css)
    local xhtml,_,_,_,source=Content.load_completed_download_chapter(workspace,chapter,index,css,true)
    if not xhtml or not source then return end
    local _,identity_text,rendered_digest=single_chapter_source(book,chapter,xhtml,
        {book_id=workspace.book_id,book_version=workspace.offline_version},source)
    local identity=FileIdentity.decode(identity_text)
    local metadata=PositionSource.bind(source,identity,"OEBPS/text/chapter.xhtml",rendered_digest)
    local record=metadata and PositionSource.decode_metadata(metadata)
    if not record then return end
    record.raw=source.data
    return {metadata=metadata,identity=identity,record=record}
end

function Content.save_chapter_epub(settings, book, chapter, xhtml, assets, css, source_identity, position_reference, output, before_commit, stage_copy, durable, bind_archive)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    os.execute("mkdir -p " .. string.format("%q", dir))
    book.cache_dir = dir
    local book_title = book.title or "WeRead"
    local plan
    if not output then
        plan=type(stage_copy)=='table' and stage_copy
            or require('weread.lib.chapter_cache_path').plan(book,chapter,dir,stage_copy)
    end
    local path = output and output.path or plan.path
    local chapter_uid=chapter.chapterUid or chapter.chapterId
    local title = chapter.title or book.title or "WeRead"
    local author = book.author or "WeRead"
    local manifest_assets = {}
    for asset_index, asset in ipairs(assets or {}) do
        table.insert(manifest_assets, [[<item id="asset_]] .. tostring(asset_index) .. [[" href="]] .. xml_escape(asset.href) .. [[" media-type="]] .. xml_escape(asset.media_type) .. [["/>]])
    end
    local position_entries = {}
    local source = resolve_position_source(position_reference, book, chapter)
    local chapter_xhtml,identity_text,rendered_digest=single_chapter_source(book,chapter,xhtml,source_identity,source)
    if source then
        append_position_entries(position_entries, manifest_assets, source, FileIdentity.decode(identity_text),
            "OEBPS/text/chapter.xhtml", rendered_digest, {})
    end
    local opf = [[<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0" prefix="dcterms: http://purl.org/dc/terms/">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="bookid">weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(chapter_uid or "chapter") .. [[</dc:identifier>
<dc:title>]] .. xml_escape(book_title) .. [[</dc:title>
<dc:creator>]] .. xml_escape(author) .. [[</dc:creator>
<dc:publisher>WeRead</dc:publisher>
<dc:source>]] .. xml_escape(WeRead.reader_url(book_id, chapter_uid)) .. [[</dc:source>
<dc:language>zh-CN</dc:language>
<meta property="dcterms:modified">]] .. utc_modified() .. [[</meta>
</metadata>
<manifest>
<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
<item id="style" href="style.css" media-type="text/css"/>
<item id="chapter" href="text/chapter.xhtml" media-type="application/xhtml+xml"/>
<item id="weread-source" href="weread-source.txt" media-type="text/plain"/>
]] .. table.concat(manifest_assets, "\n") .. [[
</manifest>
<spine>
<itemref idref="chapter"/>
</spine>
</package>]]
    local nav = [[<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Navigation</title></head>
<body>
<nav epub:type="toc" xmlns:epub="http://www.idpf.org/2007/ops">
<ol><li><a href="text/chapter.xhtml">]] .. xml_escape(title) .. [[</a></li></ol>
</nav>
</body>
</html>]]
    css = css or [[body { line-height: 1.7; margin: 5%; } img { max-width: 100%; }]]
    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = [[<?xml version="1.0" encoding="utf-8"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>]] },
        { name = "OEBPS/content.opf", data = opf },
        { name = "OEBPS/nav.xhtml", data = nav },
        { name = "OEBPS/style.css", data = css },
        { name = FileIdentity.PATH, data = identity_text },
        { name = "OEBPS/text/chapter.xhtml", data = chapter_xhtml },
    }
    for _, entry in ipairs(position_entries) do entries[#entries + 1] = entry end
    append_asset_entries(entries, assets)
    if plan and plan.nonce then
        -- Hash-based KOReader sidecars sample the beginning of the EPUB.
        table.insert(entries,2,{name='META-INF/weread-chapter-copy-id.txt',data=plan.nonce})
    end
    local guard=before_commit
    if plan then
        guard=function(target)
            if not require('weread.lib.chapter_cache_path').current(plan) then error('chapter_cache/conflict',0) end
            if before_commit then return before_commit(target) end
            return true
        end
    end
    local stamp=write_epub(path, entries, output, guard, durable, bind_archive)
    if plan and plan.target then return plan.target,require('weread.lib.chapter_cache_path').ready_copy(plan) end
    Content.register_annotation_document(book, path, { chapter })
    return path,nil,stamp
end

function Content.save_book_epub(settings, book, chapters, chapter_bodies, suffix, assets, css, cover_data, source_identity, position_sources, output, before_commit, durable)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    os.execute("mkdir -p " .. string.format("%q", dir))
    book.cache_dir = dir
    local book_title = book.title or "WeRead"
    local path = output and output.path or Content.book_epub_path(settings, book, suffix)
    local author = book.author or "WeRead"
    local description_meta = ""
    local description = xml_escape(book.intro)
    if description ~= "" then
        description_meta = "\n<dc:description>" .. description .. "</dc:description>"
    end
    local manifest_items = {
        [[<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>]],
        [[<item id="toc" href="toc.ncx" media-type="application/x-dtbncx+xml"/>]],
        [[<item id="style" href="style.css" media-type="text/css"/>]],
        [[<item id="weread-source" href="weread-source.txt" media-type="text/plain"/>]],
    }
    local spine_items = {}
    -- Resumable full-book jobs checkpoint ready-to-package XHTML files.  The
    -- archiver can stream that directory directly, avoiding one large Lua
    -- string table for the entire book at the final packaging step.
    local workspace_text_dir = type(chapter_bodies) == "table"
        and chapter_bodies.__workspace_text_dir or nil
    local workspace=workspace_text_dir and chapter_bodies.__source_workspace
    if workspace_text_dir and (not workspace or workspace.rendered_text_dir~=workspace_text_dir
        or workspace.book_id~=tostring(book_id)) then position_error(false) end
    local checks=workspace and resource_checks(workspace)
    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = [[<?xml version="1.0" encoding="utf-8"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>]] },
    }

    local cover_meta = ""
    if cover_data and #cover_data > 0 then
        local ext, mime = media_type_for(cover_data)
        local cover_img_href = "images/cover" .. ext
        table.insert(entries, { name = "OEBPS/" .. cover_img_href, data = cover_data })
        table.insert(manifest_items, [[<item id="cover-image" href="]] .. xml_escape(cover_img_href) .. [[" media-type="]] .. xml_escape(mime) .. [[" properties="cover-image"/>]])
        table.insert(manifest_items, [[<item id="cover" href="text/cover.xhtml" media-type="application/xhtml+xml"/>]])
        table.insert(spine_items, [[<itemref idref="cover"/>]])
        local cover_xhtml = [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" lang="zh-CN">
<head><title>Cover</title>
<style>html,body{margin:0;padding:0;width:100%;height:100%;overflow:hidden;}img{display:block;width:100%;height:100%;object-fit:contain;}</style>
</head>
<body><img src="../]] .. xml_escape(cover_img_href) .. [[" alt="Cover"/></body>
</html>]]
        table.insert(entries, { name = "OEBPS/text/cover.xhtml", data = cover_xhtml })
        cover_meta = '\n<meta name="cover" content="cover-image"/>'
    end

    local declared_assets={}
    for asset_index, asset in ipairs(assets or {}) do
        if declared_assets[asset.href]~=nil then declared_assets[asset.href]=false
        else declared_assets[asset.href]=asset end
        table.insert(manifest_items, [[<item id="asset_]] .. tostring(asset_index) .. [[" href="]] .. xml_escape(asset.href) .. [[" media-type="]] .. xml_escape(asset.media_type) .. [["/>]])
    end
    append_asset_entries(entries, assets)

    local source_hashes, checkpoint_version, position_bundles = {}, nil, {}
    local seen_styles = {}
    local position_uids = {}
    for chapter_index, chapter in ipairs(chapters or {}) do
        local uid = tostring(chapter.chapterUid or chapter_index)
        local filename = string.format("text/chapter-%03d.xhtml", chapter_index)
        local id = item_id("chapter_", uid)
        local title = chapter.title or ("Chapter " .. uid)
        local source,rendered_digest
        if workspace_text_dir then
            local checkpoint,names,verified_source=verified_download_chapter(workspace,chapter,chapter_index,nil,nil,checks)
            if not checkpoint then position_error(false) end
            source=verified_source
            local digest, version = checkpoint[3], checkpoint[4]
            local style=checkpoint[7]
            local rendered=read_rendered_chapter(workspace,chapter,chapter_index,style,
                source and PositionSource.MAX_RENDERED_BYTES)
            if not rendered then error("missing rendered chapter "..tostring(chapter_index),0) end
            if source then rendered_digest=Crypto.sha256_hex(rendered) end
            if names then
                for _,name in ipairs(names) do
                    local asset=declared_assets['images/'..name]
                    if not asset or asset.path~=workspace.asset_dir..'/'..name
                        or style and asset.media_type~=NATIVE_IMAGE_MIME[name:match('%.([a-z]+)$')] then
                        position_error(false)
                    end
                end
            end
            if style and not seen_styles[style] then
                seen_styles[style]=true
                local href='eink-style-'..style..'.css'
                manifest_items[#manifest_items+1]='<item id="eink-style-'..style..'" href="'..href..'" media-type="text/css"/>'
                entries[#entries+1]={name='OEBPS/'..href,path=full_style_path(workspace,style)}
            end
            if checkpoint[5] ~= tostring(book_id) then version = 0 end
            source_hashes[#source_hashes + 1] = uid .. ":" .. tostring(digest or "unknown")
            version = FileIdentity.version(version)
            if checkpoint_version == nil then checkpoint_version = version
            elseif checkpoint_version ~= version then checkpoint_version = 0 end
        else
            local reference
            source_hashes[#source_hashes + 1] = uid .. ":" .. Crypto.sha256_hex(chapter_bodies[uid] or "")
            if position_sources and position_sources.receipts then
                local receipt = position_sources.receipts[uid]
                if receipt then reference = { workspace = position_sources.workspace, receipt = receipt } end
            elseif position_sources then reference = position_sources[uid] end
            source=resolve_position_source(reference,book,chapter)
        end
        if not workspace_text_dir then
            local chapter_xhtml = [[<?xml version="1.0" encoding="utf-8"?>
<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="zh-CN">
<head>
<title>]] .. xml_escape(title) .. [[</title>
<link rel="stylesheet" type="text/css" href="../style.css"/>
</head>
<body>
]] .. body_fragment(chapter_bodies[uid] or "") .. [[
</body>
</html>]]
            table.insert(entries, { name = "OEBPS/" .. filename, data = chapter_xhtml })
            if source then rendered_digest = Crypto.sha256_hex(chapter_xhtml) end
        end
        if source then
            if position_uids[uid] then position_error(false) end
            position_uids[uid] = true
            source_hashes[#source_hashes] = source_hashes[#source_hashes] .. ":" .. source.capture_id .. ":" .. rendered_digest
            position_bundles[#position_bundles + 1] = { source = source, path = "OEBPS/" .. filename, digest = rendered_digest }
        end
        table.insert(manifest_items, [[<item id="]] .. id .. [[" href="]] .. filename .. [[" media-type="application/xhtml+xml"/>]])
        table.insert(spine_items, [[<itemref idref="]] .. id .. [["/>]])
    end

    local identity_text = FileIdentity.encode(book, chapters, source_identity,
        Crypto.sha256_hex(table.concat(source_hashes, "\n")), checkpoint_version)
    local seen_raw = {}
    for _, bundle in ipairs(position_bundles) do
        append_position_entries(entries, manifest_items, bundle.source, FileIdentity.decode(identity_text),
            bundle.path, bundle.digest, seen_raw)
    end

    local opf = [[<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0" prefix="dcterms: http://purl.org/dc/terms/">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="bookid">weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(suffix or "book") .. [[</dc:identifier>
<dc:title>]] .. xml_escape(book_title) .. [[</dc:title>
<dc:creator>]] .. xml_escape(author) .. [[</dc:creator>]] .. description_meta .. [[
<dc:publisher>WeRead</dc:publisher>
<dc:source>]] .. xml_escape(WeRead.reader_url(book_id)) .. [[</dc:source>
<dc:language>zh-CN</dc:language>
<meta property="dcterms:modified">]] .. utc_modified() .. [[</meta>]] .. cover_meta .. [[
</metadata>
<manifest>
]] .. table.concat(manifest_items, "\n") .. [[
</manifest>
<spine toc="toc">
]] .. table.concat(spine_items, "\n") .. [[
</spine>
</package>]]
    local ncx_points = build_ncx_points(chapters, function(chapter_index)
        return string.format("text/chapter-%03d.xhtml", chapter_index)
    end)
    local ncx = [[<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head>
<meta name="dtb:uid" content="weread-]] .. xml_escape(book_id) .. [[-]] .. xml_escape(suffix or "book") .. [["/>
<meta name="dtb:depth" content="6"/>
<meta name="dtb:totalPageCount" content="0"/>
<meta name="dtb:maxPageNumber" content="0"/>
</head>
<docTitle><text>]] .. xml_escape(book_title) .. [[</text></docTitle>
<navMap>
]] .. ncx_points .. [[
</navMap>
</ncx>]]
    local nav = [[<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Navigation</title></head>
<body>
<nav epub:type="toc" xmlns:epub="http://www.idpf.org/2007/ops">
<ol>
]] .. build_nav_items(chapters, function(chapter_index)
        return string.format("text/chapter-%03d.xhtml", chapter_index)
    end) .. [[
</ol>
</nav>
</body>
</html>]]
    css = css or [[body { line-height: 1.7; margin: 5%; } img { max-width: 100%; }]]
    table.insert(entries, { name = FileIdentity.PATH, data = identity_text })
    table.insert(entries, { name = "OEBPS/content.opf", data = opf })
    table.insert(entries, { name = "OEBPS/nav.xhtml", data = nav })
    table.insert(entries, { name = "OEBPS/toc.ncx", data = ncx })
    table.insert(entries, { name = "OEBPS/style.css", data = css })
    if workspace_text_dir then
        table.insert(entries, {
            name = "OEBPS/text",
            path = workspace_text_dir,
            recursive = true,
        })
    end
    write_epub(path, entries, output, before_commit, durable)
    Content.register_annotation_document(book, path, chapters)
    return path
end

function Content.rewrite_image_sources(xhtml, src_map)
    if not src_map or not next(src_map) then
        return xhtml
    end
    local function replace_src(quote, src)
        local clean = tostring(src or ""):gsub("&amp;", "&")
        local key = basename(clean:match("^[^%?#]+") or clean)
        local href = src_map[key]
        if href then
            return "src=" .. quote .. href .. quote
        end
        return "src=" .. quote .. src .. quote
    end
    xhtml = xhtml:gsub("src=(['\"])(.-)%1", replace_src)
    return xhtml
end

function Content.download_remote_images(client, xhtml, used_names, progress)
    local assets = {}
    used_names = used_names or {}
    used_names.__remote_image_hrefs = used_names.__remote_image_hrefs or {}
    local remote_image_hrefs = used_names.__remote_image_hrefs
    local function remote_url(src)
        local url = tostring(src or "")
        if url:match("^//") then
            url = "https:" .. url
        end
        if url:match("^https?://") then
            return url
        end
    end
    local img_total = 0
    xhtml:gsub('src=(["\'])(.-)%1', function(_, src)
        if remote_url(src) then
            img_total = img_total + 1
        end
    end)
    if img_total == 0 then
        return xhtml, assets
    end
    local index = 0
    local body = xhtml:gsub('src=(["\'])(.-)%1', function(quote, src)
        local url = remote_url(src)
        if not url then
            return "src=" .. quote .. src .. quote
        end
        index = index + 1
        if progress then
            progress(index, img_total)
        end
        local cached_href = remote_image_hrefs[url]
        if cached_href then
            return "src=" .. quote .. "../" .. cached_href .. quote
        end
        local ok, data = pcall(function()
            return client:get_binary(url, { referer = "https://weread.qq.com/" })
        end)
        if not ok or not data or #data == 0 then
            return "src=" .. quote .. src .. quote
        end
        local ext, mt = media_type_for(data)
        if not mt:match("^image/") then
            return "src=" .. quote .. src .. quote
        end
        local seed = basename((url:match("^[^%?#]+") or url))
        local fname = unique_asset_name(used_names, seed ~= "" and seed or ("img" .. tostring(index)), ext)
        local href = "images/" .. fname
        remote_image_hrefs[url] = href
        table.insert(assets, {
            href = href,
            media_type = mt,
            data = data,
        })
        return "src=" .. quote .. "../" .. href .. quote
    end)
    return body, assets
end

function Content.download_chapter_assets(client, book, chapter, used_names)
    if not chapter or not chapter.tar or chapter.tar == "" then
        return {}, {}
    end
    used_names = used_names or {}
    local book_id = book.book_id or book.bookId
    local referer = WeRead.reader_url(book_id, chapter.chapterUid)
    local tar_url = tostring(chapter.tar)
    if tar_url:match("^//") then
        tar_url = "https:" .. tar_url
    elseif tar_url:match("^/") then
        tar_url = "https://weread.qq.com" .. tar_url
    end
    local raw = client:get_binary(tar_url, { referer = referer })
    local assets = {}
    local src_map = {}
    for entry_index, entry in ipairs(tar_entries(raw)) do
        local ext, media_type = media_type_for(entry.data)
        if media_type:match("^image/") then
            local stem = basename(entry.name)
            local filename = unique_asset_name(used_names, stem, ext)
            local href = "images/" .. filename
            local epub_relative = "../" .. href
            table.insert(assets, {
                href = href,
                media_type = media_type,
                data = entry.data,
            })
            src_map[stem] = epub_relative
            src_map[filename] = epub_relative
        end
    end
    return assets, src_map
end

local MAX_TAR_ENTRY_BYTES = 512 * 1024 * 1024
local FILE_COPY_CHUNK_BYTES = 64 * 1024

-- Write extracted images outside the directory streamed into the EPUB. A
-- failed close or interrupted worker must not leave a truncated final image.
local function resource_image_temp(incoming_dir)
    local path=incoming_dir..'/resource-image.part'
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if not ok or not lfs then error('resource file inspection unavailable',0) end
    local mode=lfs.symlinkattributes and lfs.symlinkattributes(path,'mode') or lfs.attributes(path,'mode')
    local removed=os.remove(path)
    if mode and not removed then error('could not clear temporary resource image',0) end
    return assert(io.open(path,'wb')),path
end

local function publish_resource_image(temp, path, created)
    local ok,lfs=pcall(require,'libs/libkoreader-lfs')
    if not ok then ok,lfs=pcall(require,'lfs') end
    if not ok or not lfs then error('resource file inspection unavailable',0) end
    if lfs.symlinkattributes and lfs.symlinkattributes(path,'mode') or lfs.attributes(path,'mode') then
        error('resource image already exists',0)
    end
    local renamed,err=os.rename(temp,path)
    if not renamed then error(err or 'could not publish resource image',0) end
    created[#created+1]=path
end

local function discard_resource_images(created,temp)
    if temp then pcall(os.remove,temp) end
    for _,path in ipairs(created) do pcall(os.remove,path) end
end

-- WeRead's catalog field is named `tar`, but cloud-converted documents may
-- point it at a ZIP archive instead. KOReader already ships libarchive, so use
-- its format auto-detection for those resources while keeping the small TAR
-- reader below for the common streaming path.
local function extract_zip_images(archive_path, asset_dir, used_names, incoming_dir)
    local Archiver = require("ffi/archiver")
    local archive = Archiver.Reader:new()
    local assets = {}
    local src_map = {}
    local created,allocated,output,temp={},{},nil,nil
    local ok, err = xpcall(function()
        if not archive:open(archive_path) then
            error(archive.err or "could not open chapter resource archive")
        end
        for entry in archive:iterate() do
            if entry.mode == "file" and entry.size > 0 then
                if entry.size > MAX_TAR_ENTRY_BYTES then
                    error("chapter resource archive entry is too large")
                end
                local data = archive:extractToMemory(entry.path)
                if not data then
                    error(archive.err or "could not extract chapter resource")
                end
                local ext, media_type = media_type_for(data)
                if media_type:match("^image/") then
                    local stem = basename(entry.path)
                    local filename = unique_asset_name(used_names, stem, ext)
                    allocated[#allocated+1]=filename
                    local href = "images/" .. filename
                    local asset = { href = href, media_type = media_type }
                    if asset_dir then
                        output,temp=resource_image_temp(incoming_dir)
                        assert(output:write(data))
                        local closed,close_err=output:close();output=nil
                        if not closed then error(close_err or 'could not finish resource image',0) end
                        publish_resource_image(temp,asset_dir..'/'..filename,created);temp=nil
                        asset.path = asset_dir .. "/" .. filename
                        asset.size = #data
                        asset.store = true
                    else
                        asset.data = data
                    end
                    table.insert(assets, asset)
                    local epub_relative = "../" .. href
                    src_map[stem] = epub_relative
                    src_map[filename] = epub_relative
                end
            end
        end
    end, debug.traceback)
    if output then pcall(output.close,output) end
    archive:close()
    if not ok then
        discard_resource_images(created,temp)
        for _,name in ipairs(allocated) do used_names[name]=nil end
        error(err, 0)
    end
    return assets, src_map
end

local function extract_tar_images(tar_path, asset_dir, used_names, incoming_dir)
    local input, open_err = io.open(tar_path, "rb")
    if not input then error(open_err or "could not open chapter resource archive") end
    local assets = {}
    local src_map = {}
    local output,temp
    local created,allocated={},{}
    local ok, err = xpcall(function()
        while true do
            local header = input:read(512)
            if not header then break end
            if #header ~= 512 then error("truncated TAR header") end
            if header:match("^%z+$") then break end
            local name = trim_nulls(header:sub(1, 100))
            local size_text = trim_nulls(header:sub(125, 136)):gsub("%s", "")
            local size = tonumber(size_text, 8)
            if not size or size < 0 or size > MAX_TAR_ENTRY_BYTES then
                error("invalid TAR entry size")
            end
            local typeflag = header:sub(157, 157)
            local is_file = name ~= "" and size > 0
                and (typeflag == "0" or typeflag == "" or typeflag == "\0")
            local first_size = math.min(size, 12)
            local first = first_size > 0 and input:read(first_size) or ""
            if #first ~= first_size then error("truncated TAR entry") end
            local remaining = size - first_size
            local ext, media_type = media_type_for(first)
            local output_path
            local filename
            if is_file and media_type:match("^image/") then
                local stem = basename(name)
                filename = unique_asset_name(used_names, stem, ext)
                allocated[#allocated+1]=filename
                output_path = asset_dir .. "/" .. filename
                output,temp=resource_image_temp(incoming_dir)
                assert(output:write(first))
            end
            while remaining > 0 do
                local chunk = input:read(math.min(remaining, FILE_COPY_CHUNK_BYTES))
                if not chunk or #chunk == 0 then error("truncated TAR entry") end
                remaining = remaining - #chunk
                if output then assert(output:write(chunk)) end
            end
            if output then
                local closed,close_err=output:close();output=nil
                if not closed then error(close_err or 'could not finish resource image',0) end
                publish_resource_image(temp,output_path,created);temp=nil
                local href = "images/" .. filename
                table.insert(assets, {
                    href = href,
                    media_type = media_type,
                    path = output_path,
                    size = size,
                    store = true,
                })
                local epub_relative = "../" .. href
                local stem = basename(name)
                src_map[stem] = epub_relative
                src_map[filename] = epub_relative
            end
            local padding = (512 - size % 512) % 512
            if padding > 0 then
                local skipped = input:read(padding)
                if not skipped or #skipped ~= padding then error("truncated TAR padding") end
            end
        end
    end, debug.traceback)
    if output then pcall(output.close,output) end
    input:close()
    if not ok then
        discard_resource_images(created,temp)
        for _,name in ipairs(allocated) do used_names[name]=nil end
        error(err, 0)
    end
    return assets, src_map
end

function Content.download_chapter_assets_to_files(client, book, chapter, used_names, workspace)
    if not chapter or not chapter.tar or chapter.tar == "" then return {}, {} end
    used_names = used_names or {}
    local book_id = book.book_id or book.bookId
    local referer = WeRead.reader_url(book_id, chapter.chapterUid)
    local tar_url = tostring(chapter.tar)
    if tar_url:match("^//") then
        tar_url = "https:" .. tar_url
    elseif tar_url:match("^/") then
        tar_url = "https://weread.qq.com" .. tar_url
    end
    local tar_path = string.format("%s/chapter-%s.tar",
        workspace.incoming_dir, basename_safe(chapter.chapterUid or "unknown"))
    client:download_to_file(tar_url, tar_path, {
        referer = referer,
        max_bytes = MAX_TAR_ENTRY_BYTES,
    })
    local input = assert(io.open(tar_path, "rb"))
    local signature = input:read(4) or ""
    input:close()
    local extractor = signature:sub(1, 2) == "PK"
        and extract_zip_images or extract_tar_images
    local ok, assets, src_map = pcall(
        extractor, tar_path, workspace.asset_dir, used_names, workspace.incoming_dir)
    pcall(os.remove, tar_path)
    if not ok then error(assets, 0) end
    return assets, src_map
end

function Content.download_remote_images_to_files(client, xhtml, used_names, workspace, progress)
    local assets = {}
    used_names = used_names or {}
    used_names.__remote_image_hrefs = used_names.__remote_image_hrefs or {}
    local remote_image_hrefs = used_names.__remote_image_hrefs
    local function remote_url(src)
        local url = tostring(src or "")
        if url:match("^//") then url = "https:" .. url end
        if url:match("^https?://") then return url end
    end
    local img_total = 0
    xhtml:gsub('src=(["\'])(.-)%1', function(_, src)
        if remote_url(src) then img_total = img_total + 1 end
    end)
    local index = 0
    local body = xhtml:gsub('src=(["\'])(.-)%1', function(quote, src)
        local url = remote_url(src)
        if not url then return "src=" .. quote .. src .. quote end
        index = index + 1
        if progress then progress(index, img_total) end
        local cached_href = remote_image_hrefs[url]
        if cached_href then
            local name=cached_href:match('^images/([^/]+)$')
            local path=name and workspace.asset_dir..'/'..name
            local mt
            if path then local _;_,mt=media_type_for_file(path) end
            if mt and mt:match('^image/') then
                assets[#assets+1]={href=cached_href,media_type=mt,path=path,store=true}
                return "src=" .. quote .. "../" .. cached_href .. quote
            end
            remote_image_hrefs[url]=nil
        end
        local incoming = string.format("%s/remote-%06d.bin", workspace.incoming_dir, index)
        local ok = pcall(function()
            client:download_to_file(url, incoming, {
                referer = "https://weread.qq.com/",
                max_bytes = 64 * 1024 * 1024,
            })
        end)
        if not ok then
            pcall(os.remove, incoming)
            return "src=" .. quote .. src .. quote
        end
        local ext, mt = media_type_for_file(incoming)
        if not mt or not mt:match("^image/") then
            pcall(os.remove, incoming)
            return "src=" .. quote .. src .. quote
        end
        local seed = basename((url:match("^[^%?#]+") or url))
        local fname = unique_asset_name(used_names,
            seed ~= "" and seed or ("img" .. tostring(index)), ext)
        local output_path = workspace.asset_dir .. "/" .. fname
        local renamed = os.rename(incoming, output_path)
        if not renamed then
            pcall(os.remove, incoming)
            return "src=" .. quote .. src .. quote
        end
        local file = io.open(output_path, "rb")
        local size = file and file:seek("end") or 0
        if file then file:close() end
        local href = "images/" .. fname
        remote_image_hrefs[url] = href
        table.insert(assets, {
            href = href,
            media_type = mt,
            path = output_path,
            size = size,
            store = true,
        })
        return "src=" .. quote .. "../" .. href .. quote
    end)
    return body, assets
end

local function reader_context_error(loading)
    local tr = require("weread.lib.i18n").tr
    error(tr(loading and "Could not load this book’s reading page. Check your connection and login, then try again."
        or "The reading page could not be verified for this book. Refresh the book details and try again."), 0)
end

local function verified_reader_url(book, chapter_uid)
    local valid, url = pcall(ReaderContext.url, book, chapter_uid)
    if not valid then reader_context_error() end
    return url
end

function Content.ensure_reader_state(client, book)
    local reader_url = verified_reader_url(book)
    -- A rejected response cannot leave a previously usable download session.
    book.psvts, book.pclts, book.token = nil, nil, nil
    local loaded, reader_html = pcall(client.get_text, client, reader_url, { referer = reader_url,
        sensitive = true, diagnostic_api = "reader_context", rate_limit_signal = true })
    if not loaded then
        if reader_html == "download_read/rate_limited"
            or client.book_reading_auth_classification
                and (reader_html == "book_reading/web_expired" or reader_html == "book_reading/unavailable") then
            error(reader_html, 0)
        end
        reader_context_error(true)
    end
    local valid, state = pcall(ReaderContext.project, book, reader_html, function(encoded)
        return client:json_decode(encoded)
    end)
    if not valid then reader_context_error() end
    book.book_id = state.book_id
    book.title = book.title or state.title
    book.author = book.author or state.author
    book.psvts, book.pclts, book.token = state.psvts, state.pclts, state.token
    book.reader_url = reader_url
    ReaderState.apply_to_book(book, state)
    return state
end

--- Refresh the same-book context before each chapter download.
function Content.refresh_reader_state(client, book, chapter)
    book.reader_url = verified_reader_url(book, chapter and chapter.chapterUid)
    return Content.ensure_reader_state(client, book)
end

local function reject_reading_catalog_conflicts(row, book_id)
    if type(row) ~= "table" then return end
    if row.errCode ~= nil and tonumber(row.errCode) ~= 0
        or row.errcode ~= nil and tonumber(row.errcode) ~= 0
        or row.errorCode ~= nil and tonumber(row.errorCode) ~= 0
        or row.code ~= nil and tonumber(row.code) ~= 0 and tonumber(row.code) ~= 200
        or row.succ ~= nil and row.succ ~= true and tonumber(row.succ) ~= 1 then
        error("book_reading/catalog_rejected", 0)
    end
    local nested = type(row.book) == "table" and row.book
    if row.bookId ~= nil and tostring(row.bookId) ~= book_id
        or row.book_id ~= nil and tostring(row.book_id) ~= book_id
        or nested and (nested.bookId ~= nil and tostring(nested.bookId) ~= book_id
            or nested.book_id ~= nil and tostring(nested.book_id) ~= book_id) then
        error("book_reading/catalog_rejected", 0)
    end
    return row.bookId or row.book_id or (nested and (nested.bookId or nested.book_id))
end

-- A successful single-book response can still be unusable. Keep explicit
-- service errors and foreign book IDs distinct from a missing chapter list.
local function reading_catalog(payload, book_id)
    reject_reading_catalog_conflicts(payload, book_id)
    local rows = type(payload) == "table" and (payload.data or payload)
    if type(rows) == "table" then
        reject_reading_catalog_conflicts(rows, book_id)
        local single = rows.bookId ~= nil or rows.updated ~= nil
        local records = single and { rows } or rows
        local matching, malformed = 0, false
        for key, row in pairs(records) do
            if type(key) == "number" then
                local row_id = reject_reading_catalog_conflicts(row, book_id)
                if row_id then matching = matching + 1 end
                if type(row) ~= "table" then malformed = true end
            end
        end
        if matching > 1 then error("book_reading/catalog_rejected", 0) end
        if malformed then error("book_reading/catalog_unavailable", 0) end
    end
    local ok, chapters = pcall(Content.normalize_chapters, payload, book_id)
    if not ok or type(chapters) ~= "table" then error("book_reading/catalog_unavailable", 0) end
    local length, seen, malformed = #chapters, 0, false
    for key, chapter in pairs(chapters) do
        reject_reading_catalog_conflicts(chapter, book_id)
        seen = seen + 1
        if type(key) ~= "number" or key < 1 or key > length or key % 1 ~= 0 or type(chapter) ~= "table" then
            malformed = true
        end
    end
    if malformed or seen ~= length then error("book_reading/catalog_unavailable", 0) end
    ok, chapters = pcall(Content.readable_chapters, chapters)
    if not ok or #chapters == 0 then error("book_reading/catalog_unavailable", 0) end
    return chapters
end

function Content.fetch_catalog(client, book, options)
    local book_id = book.book_id or book.bookId
    local reader_url = verified_reader_url(book)
    local loaded, catalog = pcall(client.post_json, client, "https://weread.qq.com/web/book/chapterInfos", {
        bookIds = { tostring(book_id) },
    }, { referer = reader_url, sensitive = true, diagnostic_api = "chapter_catalog", rate_limit_signal = true })
    if not loaded then
        if catalog == "download_read/rate_limited"
            or client.book_reading_auth_classification
                and (catalog == "book_reading/web_expired" or catalog == "book_reading/unavailable") then error(catalog, 0) end
        if options and options.reading_fallback and catalog == "sensitive_json_invalid" then
            error("book_reading/catalog_unavailable", 0)
        end
        error(require("weread.lib.i18n").tr("Could not load this book’s chapter list. Check your connection and login, then try again."), 0)
    end
    local chapters
    if options and options.reading_fallback then chapters = reading_catalog(catalog, tostring(book_id))
    else chapters = Content.readable_chapters(Content.normalize_chapters(catalog, book_id)) end
    book.chapters = chapters
    return chapters,require('weread.lib.catalog_source_version').read(catalog,tostring(book_id))
end

function Content.fetch_chapter_shard(client, _settings, book, chapter, endpoint)
    if not book.psvts then
        Content.ensure_reader_state(client, book)
    end
    local book_id = book.book_id or book.bookId
    if not chapter then
        error("chapter is required")
    end

    local chapter_url = WeRead.reader_url(book_id, chapter.chapterUid)
    local is_style_shard = endpoint:find("/e_2", 1, true) ~= nil
    local params = WeRead.make_content_params(book_id, chapter.chapterUid, book.psvts, {
        sc = 1,
        style = is_style_shard,
    })
    local text, code = client:request({
        url = "https://weread.qq.com" .. endpoint,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json;charset=UTF-8",
            ["Origin"] = "https://weread.qq.com",
            ["Referer"] = chapter_url,
        },
        body = client:json_encode(params),
    })
    if code == 429 then error("download_read/rate_limited", 0) end
    if not code or code < 200 or code >= 300 then
        error(endpoint .. " failed: HTTP " .. tostring(code or "unknown"))
    end
    if text == "{}" then
        -- TXT's second shard may be explicitly empty. A failed request is
        -- different: it must not be silently treated as an empty shard.
        if endpoint == "/web/book/chapter/t_1" then return "" end
        error(endpoint .. " returned empty object")
    end
    return text
end

Content.TXT_STYLE = '.wr-txt-line { white-space: pre-wrap; }'
local TXT_PREFIX = '<?xml version="1.0" encoding="utf-8"?>\n'
    .. '<html xmlns="http://www.w3.org/1999/xhtml"><head><title></title>'
    .. '<style type="text/css">' .. Content.TXT_STYLE .. '</style></head>\n<body>\n'
local TXT_SUFFIX = '\n</body></html>'
local TXT_PARAGRAPH = '<p class="wr-txt-line">'

function Content.txt_to_xhtml(text, max_bytes)
    local remaining = max_bytes and max_bytes - #TXT_PREFIX - #TXT_SUFFIX or math.huge
    if remaining < 0 then return nil end
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local parts = {}
    -- Preserve leading/trailing whitespace and empty lines; HTML's default
    -- whitespace collapsing otherwise loses indentation and paragraph gaps.
    -- A non-breaking space keeps a blank paragraph visible in CRE.
    if text ~= "" then
        if text:sub(-1) ~= "\n" then text = text .. "\n" end
        for line in text:gmatch("(.-)\n") do
            remaining = remaining - #TXT_PARAGRAPH - #'</p>' - (#parts > 0 and 1 or 0)
            if #line > remaining then return nil end
            -- CRE's HTML parser collapses whitespace before applying CSS.
            -- Encode indentation and repeated spaces explicitly, keeping a
            -- regular break opportunity within long runs and between words.
            local body = xml_escape(line:gsub("\t", "    "))
            local blank = line:match("^%s*$") and "&#160;" or ""
            remaining = remaining - #body - #blank
            if remaining < 0 then return nil end
            body = body:gsub("()( +)", function(at, spaces)
                local leading = at == 1 or at == 4 and body:sub(1, 3) == "\239\187\191"
                local trailing = at + #spaces - 1 == #body
                if #spaces == 1 and not leading and not trailing then return spaces end
                local groups, rest = math.floor(#spaces / 8), #spaces % 8
                local keep_break = rest > 0 and not leading and not trailing
                local entities = groups * 7 + rest - (keep_break and 1 or 0)
                remaining = remaining - entities * (#'&#160;' - 1)
                if remaining < 0 then return nil end
                local encoded = (string.rep("&#160;", 7) .. " "):rep(groups)
                if keep_break then
                    return encoded .. string.rep("&#160;", rest - 1) .. " "
                end
                return encoded .. string.rep("&#160;", rest)
            end)
            if remaining < 0 then return nil end
            table.insert(parts, TXT_PARAGRAPH .. body .. blank .. '</p>')
        end
    end
    return TXT_PREFIX .. table.concat(parts, "\n") .. TXT_SUFFIX
end

function Content.fetch_txt_as_xhtml(client, settings, book, chapter)
    local t0 = Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/t_0")
    if type(t0) ~= "string" or #t0 <= 32 then error("Invalid TXT first shard") end
    local t1 = Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/t_1")
    if type(t1) ~= "string" or #t1 > 0 and (#t1 < 32
        or #t1 == 32 and t1 ~= Crypto.md5_hex(""):upper()) then
        error("Invalid TXT second shard")
    end
    local plain = Content.decode_content_shards(t0, t1, "")
    Content.cache_annotation_source(settings, book, chapter, plain, true)
    local source = PositionSource.capture(book, chapter, plain, "web_txt")
    return Content.txt_to_xhtml(plain), source
end

function Content.fetch_chapter_xhtml(client, settings, book, chapter)
    Content.refresh_reader_state(client, book, chapter)

    if book._content_format == "txt" then
        return Content.fetch_txt_as_xhtml(client, settings, book, chapter)
    end

    local ok, e0 = pcall(Content.fetch_chapter_shard, client, settings, book, chapter, "/web/book/chapter/e_0")

    if ok and e0:sub(1, 1) == "{" and e0:find('"bookId"', 1, true) then
        book._content_format = "txt"
        return Content.fetch_txt_as_xhtml(client, settings, book, chapter)
    end

    if not ok then
        error(e0, 0)
    end

    book._content_format = "epub"
    local raw = Content.decode_content_shards(
        e0,
        Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_1"),
        Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_3")
    )
    local source = PositionSource.capture(book, chapter, raw, "web_xhtml")
    return raw, source
end

-- True when the text following the literal "0" of a font-size declaration
-- (already captured by the caller's pattern) is only an optional unit plus
-- whitespace and an optional !important flag, i.e. the declared size really is
-- zero. Zero times any unit is still zero length, so an empty tail (bare 0) and
-- every letter-unit form (px/em/rem/vh/...) count; fractional sizes such as
-- 0.5rem never match because "." is not a letter.
local function is_zero_font_size(tail)
    local value = tail:lower():match("^%s*(.-)%s*$")
    if value:sub(-10) == "!important" then
        value = (value:match("^(.-)%s*!important$") or ""):match("^%s*(.-)%s*$")
    end
    return value == "" or value == "%" or value:match("^%a+$") ~= nil
end

-- Known limitations: property-name matching is case-sensitive (all observed
-- WeRead shards are lowercase), a CSS comment containing exactly
-- "font-size: 0" may have its interior rewritten without structural harm, and
-- only top-level rules naming exactly html/body are touched (:root,
-- descendant selectors and @media-wrapped rules are left as-is).

-- True when the selector list names nothing but the root elements, i.e. every
-- comma-separated selector is exactly html or body (case- and
-- whitespace-insensitive). Compound selectors such as "body p" or
-- "body, .wrapper" also style other content, so they never qualify.
local function is_root_selector_list(selectors)
    local count = 0
    for selector in (selectors or ""):gmatch("[^,]+") do
        count = count + 1
        local name = selector:lower():gsub("^%s+", ""):gsub("%s+$", "")
        if name ~= "html" and name ~= "body" then return false end
    end
    return count > 0
end

-- Remove every zero `font-size` declaration from one braceless declaration
-- block. The sentinel "{" guarantees the boundary capture below always has a
-- character to inspect, even when the declaration opens the block.
local function strip_zero_font_sizes(block)
    local removed = 0
    local cleaned = ("{" .. block):gsub("([^%w%-])(%s*)font%-size%s*:%s*0([^;}]*)(;?)", function(boundary, leading, tail, _terminator)
        if not is_zero_font_size(tail) then
            return nil -- keep fractional sizes such as 0.5rem untouched
        end
        removed = removed + 1
        return boundary .. leading
    end)
    return cleaned:sub(2), removed
end

-- Strip hostile `font-size: 0` declarations from server-provided book css, but
-- only inside rules whose selector list is exactly `html` and/or `body`.
-- WeRead shards occasionally ship `html, body { ... font-size: 0; }`; WeRead's
-- own apps ignore root-element sizing but crengine honors it, collapsing the
-- whole book to a near-zero font size on device. Elsewhere `font-size: 0` can
-- be intentional (e.g. hiding whitespace between inline-block items), so every
-- other rule passes through verbatim.
local function sanitize_book_css_pass(css)
    local removed = 0
    -- Scan whole `selector { block }` units (balanced braces); untouched units
    -- are returned verbatim so no other declaration can be disturbed.
    local sanitized = css:gsub("([^{}]*)(%b{})", function(prelude, block)
        -- Text before the last ";" belongs to an at-rule or a previous
        -- statement, not to this block's selector list.
        local selectors = prelude:match("[^;]*$") or ""
        if not is_root_selector_list(selectors) then
            return prelude .. block
        end
        local cleaned, dropped = strip_zero_font_sizes(block:sub(2, -2))
        removed = removed + dropped
        return prelude .. "{" .. cleaned .. "}"
    end)
    return sanitized, removed
end

function Content.sanitize_book_css(css)
    if type(css) ~= "string" or css == "" then
        return css, 0
    end
    -- Each pass consumes one boundary character per match, so adjacent zero
    -- declarations ("font-size:0;font-size:0") need repeated passes until the
    -- fixpoint; the cap only guards pathological input.
    local removed_total = 0
    local sanitized = css
    for _i = 1, 16 do
        local removed
        sanitized, removed = sanitize_book_css_pass(sanitized)
        removed_total = removed_total + removed
        if removed == 0 then break end
    end
    return sanitized, removed_total
end

function Content.fetch_chapter_css(client, settings, book, chapter)
    local ok, css = pcall(function()
        return Content.decode_content_shard(Content.fetch_chapter_shard(client, settings, book, chapter, "/web/book/chapter/e_2"))
    end)
    if not ok and (css == "download_read/rate_limited"
        or client.book_reading_auth_classification and css == "book_reading/web_expired") then error(css, 0) end
    if ok then
        local sanitized, removed = Content.sanitize_book_css(css)
        if removed > 0 then
            logger.warn("removed ", removed, " hostile font-size:0 declarations from book css")
        end
        return sanitized
    end
    return nil
end


-- Downloads always contain clean text. Annotation data is synchronized later.
local function apply_chapter_annotations(_client, _settings, _book, _chapter, xhtml, css)
    return xhtml, css
end

function Content.cache_annotation_source(settings, book, chapter, xhtml, raw_text)
    if book._content_format == "txt" and not raw_text then return end
    local ok, err = pcall(function()
        local Source = require("weread.lib.annotation_source")
        require("weread.lib.annotation_store"):new(settings):put(
            book.book_id or book.bookId, "original", tostring(chapter.chapterUid or chapter.chapterId),
            raw_text and Source.plain(xhtml) or Source.index(xhtml),
            tostring(chapter.chapterUid or chapter.chapterId))
    end)
    -- A cache failure must not turn a successful text download into a failure.
    if not ok then logger.warn("annotation source cache:", tostring(err)) end
end

function Content.register_annotation_document(book, path, chapters)
    local list = {}
    for _, chapter in ipairs(chapters) do
        list[#list + 1] = { chapterUid = chapter.chapterUid or chapter.chapterId,
            title = chapter.title, chapterIdx = chapter.chapterIdx }
    end
    book.annotation_documents = book.annotation_documents or {}
    book.annotation_documents[path] = { chapters = list, clean = true }
end

function Content.fetch_chapter_epub(client, settings, book, chapter)
    local book_id = book.book_id or book.bookId
    local source_identity = FileIdentity.capture(book)
    local xhtml, source = Content.fetch_chapter_xhtml(client, settings, book, chapter)
    Content.cache_annotation_source(settings, book, chapter, xhtml)
    local css = Content.fetch_chapter_css(client, settings, book, chapter)
    xhtml, css = apply_chapter_annotations(client, settings, book, chapter, xhtml, css)
    local assets = {}
    local cache = settings:get("cache", {})
    if cache.download_book_images then
        local used_names = {}
        local src_map
        assets, src_map = Content.download_chapter_assets(client, book, chapter, used_names)
        xhtml = Content.rewrite_image_sources(xhtml, src_map)
        local inline_xhtml, inline_assets = Content.download_remote_images(client, xhtml, used_names)
        xhtml = inline_xhtml
        for _, a in ipairs(inline_assets) do
            table.insert(assets, a)
        end
    end
    local path = Content.save_chapter_epub(settings, book, chapter, xhtml, assets, css, source_identity, source)
    book.cached_chapters = book.cached_chapters or {}
    book.cached_chapters[tostring(chapter.chapterUid)] = path
    book.cached_file = path
    book.chapter_uid = chapter.chapterUid
    book.chapter_idx = chapter.chapterIdx
    book.reader_url = book.reader_url or WeRead.reader_url(book_id)
    return path, chapter
end

function Content.fetch_single_chapter_content(client, settings, book, chapter, state)
    state = state or {}
    local xhtml, source = Content.fetch_chapter_xhtml(client, settings, book, chapter)
    Content.cache_annotation_source(settings, book, chapter, xhtml)
    if not state.css then
        state.css = Content.fetch_chapter_css(client, settings, book, chapter)
    end
    xhtml, state.css = apply_chapter_annotations(client, settings, book, chapter, xhtml, state.css)
    local chapter_assets = {}
    local cache = settings:get("cache", {})
    if cache.download_book_images then
        state.used_asset_names = state.used_asset_names or {}
        local tar_assets, src_map = Content.download_chapter_assets(client, book, chapter, state.used_asset_names)
        for _, asset in ipairs(tar_assets) do
            table.insert(chapter_assets, asset)
        end
        xhtml = Content.rewrite_image_sources(xhtml, src_map)
        local inline_xhtml, inline_assets = Content.download_remote_images(client, xhtml, state.used_asset_names)
        xhtml = inline_xhtml
        for _, a in ipairs(inline_assets) do
            table.insert(chapter_assets, a)
        end
    end
    return xhtml, chapter_assets, source
end

-- Split chapter downloading around annotation fetching so the UI can request
-- thought batches cooperatively instead of blocking inside Thoughts.apply().
function Content.fetch_single_chapter_source(client, settings, book, chapter, state)
    state = state or {}
    local xhtml, source = Content.fetch_chapter_xhtml(client, settings, book, chapter)
    Content.cache_annotation_source(settings, book, chapter, xhtml)
    if not state.css then
        state.css = Content.fetch_chapter_css(client, settings, book, chapter)
    end
    return xhtml, source
end

function Content.finalize_single_chapter_content(client, settings, book, chapter, xhtml, state)
    state = state or {}
    local chapter_assets = {}
    local cache = settings:get("cache", {})
    if cache.download_book_images then
        state.used_asset_names = state.used_asset_names or {}
        local tar_assets, src_map
        if state.workspace then
            tar_assets, src_map = Content.download_chapter_assets_to_files(
                client, book, chapter, state.used_asset_names, state.workspace)
        else
            tar_assets, src_map = Content.download_chapter_assets(
                client, book, chapter, state.used_asset_names)
        end
        for _, asset in ipairs(tar_assets) do
            table.insert(chapter_assets, asset)
        end
        xhtml = Content.rewrite_image_sources(xhtml, src_map)
        local inline_xhtml, inline_assets
        if state.workspace then
            inline_xhtml, inline_assets = Content.download_remote_images_to_files(
                client, xhtml, state.used_asset_names, state.workspace,
                state.image_progress)
        else
            inline_xhtml, inline_assets = Content.download_remote_images(
                client, xhtml, state.used_asset_names, state.image_progress)
        end
        xhtml = inline_xhtml
        for _, asset in ipairs(inline_assets) do
            table.insert(chapter_assets, asset)
        end
    end
    return xhtml, chapter_assets
end

function Content.fetch_chapters_epub(client, settings, book, chapters, options)
    options = options or {}
    local source_identity = FileIdentity.capture(book)
    local selected = {}
    local bodies = {}
    local assets = {}
    local used_asset_names = {}
    local cache = settings:get("cache", {})
    local css
    local workspace = Content.create_download_workspace(settings, book)
    local receipts = {}
    local ok, path = pcall(function()
        for chapter_index, chapter in ipairs(chapters or {}) do
            if options.progress then
                options.progress(chapter_index, #chapters, chapter, "text")
            end
            local xhtml, source = Content.fetch_chapter_xhtml(client, settings, book, chapter)
            local uid = tostring(chapter.chapterUid or chapter_index)
            receipts[uid] = Content.store_position_source(workspace, book, chapter, source)
            FileIdentity.check(source_identity, book)
            Content.cache_annotation_source(settings, book, chapter, xhtml)
            if not css then
                css = Content.fetch_chapter_css(client, settings, book, chapter)
            end
            xhtml, css = apply_chapter_annotations(client, settings, book, chapter, xhtml, css)
            if cache.download_book_images then
                if options.progress then
                    options.progress(chapter_index, #chapters, chapter, "images")
                end
                local chapter_assets, src_map = Content.download_chapter_assets(client, book, chapter, used_asset_names)
                for _, asset in ipairs(chapter_assets) do
                    table.insert(assets, asset)
                end
                xhtml = Content.rewrite_image_sources(xhtml, src_map)
                local inline_xhtml, inline_assets = Content.download_remote_images(client, xhtml, used_asset_names)
                xhtml = inline_xhtml
                for _, a in ipairs(inline_assets) do
                    table.insert(assets, a)
                end
            end
            table.insert(selected, chapter)
            bodies[uid] = xhtml
        end
        if #selected == 0 then
            error("No readable chapter found")
        end
        return Content.save_book_epub(settings, book, selected, bodies, options.suffix or "book", assets, css, nil, source_identity,
            { workspace = workspace, receipts = receipts })
    end)
    Content.cleanup_download_workspace(workspace)
    if not ok then error(path, 0) end
    book.cached_chapters = book.cached_chapters or {}
    for chapter_index, chapter in ipairs(selected) do
        book.cached_chapters[tostring(chapter.chapterUid or chapter_index)] = path
    end
    book.cached_file = path
    book.reader_url = book.reader_url or WeRead.reader_url(book.book_id or book.bookId)
    return path, selected
end

function Content.fetch_first_chapter(client, settings, book)
    Content.ensure_reader_state(client, book)
    local chapters = book.chapters or Content.load_catalog_cache(client, settings, book)
    if not chapters then
        chapters = Content.fetch_catalog(client, book)
        Content.save_catalog_cache(client, settings, book, chapters)
    end
    local chapter = Content.first_readable_chapter(chapters)
    if not chapter then
        error("No readable chapter found")
    end
    return Content.fetch_chapter_epub(client, settings, book, chapter)
end

function Content.parse_mp_articles(data)
    local articles = {}
    for _, group in ipairs(data.reviews or {}) do
        for _, sub in ipairs(group.subReviews or {}) do
            local review = sub.review or sub
            local mp = review.mpInfo or {}
            local review_ids = {}
            local seen_ids = {}
            for _, review_id in ipairs({ sub.reviewId, review.reviewId, mp.originalId }) do
                review_id = tostring(review_id or "")
                if review_id ~= "" and not seen_ids[review_id] then
                    seen_ids[review_id] = true
                    table.insert(review_ids, review_id)
                end
            end
            table.insert(articles, {
                reviewId = review.reviewId or sub.reviewId or "",
                reviewIds = review_ids,
                originalId = mp.originalId or "",
                bookId = review.belongBookId or "",
                sourceUrl = mp.content_url or mp.contentUrl or mp.source_url or mp.sourceUrl or mp.url
                    or review.content_url or review.contentUrl or review.source_url or review.sourceUrl or review.url or "",
                title = mp.title or "",
                pic_url = mp.pic_url or "",
                createTime = review.createTime or 0,
            })
        end
    end
    return articles
end

function Content.extract_mp_body(html)
    html = tostring(html or "")
    local body = html:match('<div[^>]*id="js_content"[^>]*>(.-)</div>%s*<script')
    if not body then
        body = html:match('class="rich_media_content[^"]*"[^>]*>(.-)</div>%s*<script')
    end
    if not body then
        body = html:match('<div[^>]*id="js_content"[^>]*>(.*)')
    end
    if not body or body == "" then
        return nil
    end
    body = body:gsub("<script.-</script>", "")
    body = body:gsub("<style.-</style>", "")
    body = body:gsub(' src=""', '')
    body = body:gsub(" src=''", "")
    body = body:gsub("data%-src=", "src=")
    return body
end

local function normalize_void_elements(html)
    html = html:gsub("<(br)%s*>", "<%1/>")
    html = html:gsub("<(hr)%s*>", "<%1/>")
    html = html:gsub("<(img)(%s[^>]-)>", function(tag, attrs)
        if not attrs:match("/$") then
            return "<" .. tag .. attrs .. "/>"
        end
        return "<" .. tag .. attrs .. ">"
    end)
    return html
end

local function strip_mp_reader_font_styles(html)
    local blocked = {
        ["font"] = true,
        ["font-family"] = true,
        ["line-height"] = true,
        ["color"] = true,
        ["-webkit-text-fill-color"] = true,
        ["opacity"] = true,
        ["page-break-before"] = true,
        ["page-break-after"] = true,
        ["page-break-inside"] = true,
        ["break-before"] = true,
        ["break-after"] = true,
        ["break-inside"] = true,
        ["text-size-adjust"] = true,
        ["-webkit-text-size-adjust"] = true,
    }

    local function relative_heading_size(value)
        local lower = tostring(value or ""):lower():gsub("%s*!important%s*$", "")
        local px = tonumber(lower:match("^%s*([%d%.]+)%s*px%s*$"))
        if px then
            return px >= 18 and string.format("%.2fem", px / 16) or nil
        end
        local pt = tonumber(lower:match("^%s*([%d%.]+)%s*pt%s*$"))
        if pt then
            return pt >= 13.5 and string.format("%.2fem", pt / 12) or nil
        end
        local rem = tonumber(lower:match("^%s*([%d%.]+)%s*rem%s*$"))
        if rem then
            return rem > 1.05 and string.format("%.2fem", rem) or nil
        end
        local em = tonumber(lower:match("^%s*([%d%.]+)%s*em%s*$"))
        if em then
            return em > 1.05 and string.format("%.2fem", em) or nil
        end
        local percent = tonumber(lower:match("^%s*([%d%.]+)%s*%%%s*$"))
        if percent then
            return percent > 105 and string.format("%.0f%%", percent) or nil
        end
        local keyword = lower:match("^%s*(.-)%s*$")
        if keyword == "large" or keyword == "larger" or keyword == "x-large" or keyword == "xx-large" then
            return keyword
        end
        return nil
    end

    return tostring(html or ""):gsub('style=(["\'])(.-)%1', function(quote, style)
        local kept = {}
        for decl in style:gmatch("[^;]+") do
            local name, value = decl:match("^%s*([^:]+)%s*:%s*(.-)%s*$")
            if name and value then
                local property = name:lower()
                if property == "font-size" then
                    local heading_size = relative_heading_size(value)
                    if heading_size then
                        table.insert(kept, "font-size: " .. heading_size)
                    end
                elseif not blocked[property] then
                    table.insert(kept, name .. ": " .. value)
                end
            end
        end
        if #kept == 0 then
            return ""
        end
        return "style=" .. quote .. table.concat(kept, "; ") .. quote
    end)
end

function Content.strip_mp_images(html)
    html = tostring(html or "")
    html = html:gsub(
        "<[pP][iI][cC][tT][uU][rR][eE][^>]*>.-</[pP][iI][cC][tT][uU][rR][eE]%s*>",
        ""
    )
    html = html:gsub("<[iI][mM][gG][^>]*>", "")
    html = html:gsub("</[iI][mM][gG]%s*>", "")
    html = html:gsub("<[sS][oO][uU][rR][cC][eE][^>]*>", "")
    return html
end

local function strip_blank_mp_blocks(html)
    html = tostring(html or "")
    html = html:gsub("<mp%-common%-profile[^>]->.-</mp%-common%-profile>", "")
    html = html:gsub("<mp%-style%-type[^>]->.-</mp%-style%-type>", "")
    html = html:gsub("<[bB][rR]%s*/?%s*>", "<br/>")
    html = html:gsub("&nbsp;", " ")
    html = html:gsub("&#160;", " ")
    html = html:gsub("&#x[aA]0;", " ")
    html = html:gsub("\194\160", " ")

    for _ = 1, 12 do
        local previous = html
        for _, tag in ipairs({ "a", "span", "p", "section", "div", "figure", "picture" }) do
            html = html:gsub("<" .. tag .. "[^>]->%s*<br/>%s*</" .. tag .. ">", "")
            html = html:gsub("<" .. tag .. "[^>]->%s*</" .. tag .. ">", "")
        end
        if html == previous then
            break
        end
    end

    for _ = 1, 4 do
        local updated = html:gsub("(%s*<br/>%s*)%s*<br/>%s*", "<br/>")
        if updated == html then
            break
        end
        html = updated
    end
    html = html:gsub("\n%s*\n%s*\n+", "\n\n")
    return html
end

function Content.mp_article_path(settings, book, article)
    local book_id = book.book_id or book.bookId
    local dir = Content.book_resolved_dir(settings, book_id, book)
    local Identity=require('weread.lib.mp_cache_identity')
    local key=Identity.key(book,article)
    local path=key and Identity.path(dir,key)
    if not path then error(require('weread.lib.plugin_util').tr('This article has no stable identifier. Refresh the article list before downloading.'),0) end
    return path
end

function Content.mp_article_legacy_path(settings,book,article)
    local dir=Content.book_resolved_dir(settings,book.book_id or book.bookId,book)
    local title = filename_safe(article.title or "article")
    return dir .. "/" .. title .. ".html"
end

local function prepare_mp_article_cache(settings,book,article)
    local Identity=require('weread.lib.mp_cache_identity')
    local root=Content.book_resolved_dir(settings,book.book_id or book.bookId,book)
    local key=Identity.key(book,article)
    if not key or not Identity.prepare(root,key) then
        error(require('weread.lib.plugin_util').tr('Could not save this article cache. The previous cache is kept.'),0)
    end
    return root,key
end

-- MP articles are kept as standalone HTML files, so embedding every image as a
-- base64 data URL retains both the binary and encoded copies in Lua memory and
-- makes large articles exceed the RAM available on older e-readers. Stream the
-- images into an article-specific directory and reference those files instead.
local MP_IMAGE_MAX_BYTES = 64 * 1024 * 1024

local function mp_image_url(src)
    local url = tostring(src or ""):gsub("&amp;", "&")
    if url:match("^//") then url = "https:" .. url end
    if not url:match("^https?://mmbiz%.qpic%.cn/")
        and not url:match("^https?://mmbiz%.qlogo%.cn/") then
        return nil
    end
    return url
end

local function mp_article_asset_name(book, article)
    local key = tostring(article.reviewId or "")
    if key == "" then key = tostring(article.originalId or "") end
    if key == "" then
        key = tostring(article.bookId or book.book_id or book.bookId or "")
    end
    if key == "" then key = tostring(article.title or "article") end
    return ".weread-mp-" .. basename_safe(key) .. "-assets"
end

-- Older title-based HTML refers to this directory beside its original file.
Content.mp_article_asset_name = mp_article_asset_name

function Content.download_mp_images_to_files(
        client, settings, book, article, body_html, progress)
    prepare_mp_article_cache(settings,book,article)
    body_html = tostring(body_html or "")
    local html_path = Content.mp_article_path(settings, book, article)
    local article_dir = html_path:match("^(.*)/[^/]+$")
    if not article_dir then
        error("Could not resolve public-account article directory")
    end

    local asset_name = mp_article_asset_name(book, article)
    local asset_dir = article_dir .. "/" .. asset_name
    make_path(asset_dir)

    local unique_urls = {}
    local total = 0
    body_html:gsub([=[src=(["'])([^"']-)["']]=], function(_quote, src)
        local url = mp_image_url(src)
        if url and unique_urls[url] == nil then
            unique_urls[url] = false
            total = total + 1
        end
    end)

    local resolved = {}
    local index = 0
    local downloaded = 0
    local body = body_html:gsub([=[src=(["'])([^"']-)["']]=], function(quote, src)
        local url = mp_image_url(src)
        if not url then return "src=" .. quote .. src .. quote end

        if resolved[url] ~= nil then
            local relative = resolved[url]
            return relative and ("src=" .. quote .. relative .. quote)
                or ("src=" .. quote .. src .. quote)
        end

        index = index + 1
        if progress then progress(index, total) end

        local stem = string.format("img-%04d", index)
        local incoming = asset_dir .. "/" .. stem .. ".download"
        local ok, download_error = pcall(function()
            client:download_to_file(url, incoming, {
                accept = "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8",
                referer = "https://weread.qq.com/",
                max_bytes = MP_IMAGE_MAX_BYTES,
            })
        end)
        if not ok then
            resolved[url] = false
            logger.warn("MP image download failed:", "index=", tostring(index),
                "error=", tostring(download_error))
            pcall(os.remove, incoming)
            collectgarbage("step", 64)
            return "src=" .. quote .. src .. quote
        end

        local ext, media_type, detect_error = media_type_for_file(incoming)
        if not ext or ext == ".bin"
            or not tostring(media_type):match("^image/") then
            resolved[url] = false
            logger.warn("MP image response is not a supported image:",
                "index=", tostring(index),
                "error=", tostring(detect_error or media_type))
            pcall(os.remove, incoming)
            collectgarbage("step", 64)
            return "src=" .. quote .. src .. quote
        end

        local filename = stem .. ext
        local final_path = asset_dir .. "/" .. filename
        pcall(os.remove, final_path)
        local renamed, rename_error = os.rename(incoming, final_path)
        if not renamed then
            resolved[url] = false
            logger.warn("MP image commit failed:", "index=", tostring(index),
                "error=", tostring(rename_error))
            pcall(os.remove, incoming)
            collectgarbage("step", 64)
            return "src=" .. quote .. src .. quote
        end

        local relative = asset_name .. "/" .. filename
        resolved[url] = relative
        downloaded = downloaded + 1
        collectgarbage("step", 64)
        return "src=" .. quote .. relative .. quote
    end)

    logger.info("MP images stored as local files:",
        "downloaded=", tostring(downloaded), "total=", tostring(total))
    return body
end

function Content.mp_article_cached_path(settings, book, article)
    local Identity=require('weread.lib.mp_cache_identity')
    local root=Content.book_resolved_dir(settings,book.book_id or book.bookId,book)
    local key=Identity.key(book,article)
    if key then
        local current,reason,info=require('weread.lib.mp_cache_versions').resolve(root,key)
        if current then return current,'identity',info end
        if reason=='invalid' then return nil,'identity_mismatch' end
    end
    local path=key and Identity.path(root,key)
    if path then
        local lfs=require('libs/libkoreader-lfs')
        local info=lfs.symlinkattributes(path)
        if info then
            if Identity.valid(root,key) then return path,'identity',info end
            return nil,'identity_mismatch'
        end
    end
    local html_path=Content.mp_article_legacy_path(settings,book,article)
    local legacy_path,legacy_info
    for _i,legacy in ipairs({html_path,(html_path:gsub('%.html$','.epub'))}) do
        local info=require('libs/libkoreader-lfs').symlinkattributes(legacy)
        if info and info.mode=='file' then
            local file=io.open(legacy,'rb')
            if file then file:close();legacy_path,legacy_info=legacy,info;break end
        end
    end
    if not legacy_path then return nil end
    local catalog=book.mp_articles
    if type(catalog)~='table' and type(settings.get)=='function' then
        local record=settings:get('books',{})[book.book_id or book.bookId]
        catalog=type(record)=='table' and record.mp_articles or nil
    end
    local allowed,reason=Identity.legacy_allowed(book,article,catalog,function(row) return filename_safe(row.title or 'article') end)
    if not allowed then return nil,reason end
    return legacy_path,'legacy',legacy_info
end

function Content.render_mp_article_html(article, body_html, key, revision)
    local title = article.title or "Article"
    local revision_marker = ""
    if revision ~= nil then
        assert(type(revision) == "string" and #revision == 16 and revision:match("^[a-f0-9]+$"),
            "invalid MP cache revision")
        -- KOReader's hash metadata uses sampled bytes. Put the immutable
        -- attempt identity in the first sample, including for image-free bodies.
        revision_marker = '<meta name="weread-mp-cache-revision" content="' .. revision .. '"/>\n'
    end
    body_html = strip_mp_reader_font_styles(body_html)
    body_html = strip_blank_mp_blocks(body_html)

    local html = [[<!DOCTYPE html>
<html lang="zh-CN">
<head>
]] .. require('weread.lib.mp_cache_identity').marker(key) .. revision_marker .. [[
<meta charset="utf-8"/>
<title>]] .. xml_escape(title) .. [[</title>
<style>
html, body {
  color: #000 !important;
  font-size: 1em !important;
  line-height: 1.7;
  margin: 0;
  padding: 0;
  -webkit-text-size-adjust: 100%;
  text-size-adjust: 100%;
}
body {
  margin: 0 !important;
  padding: 0 !important;
}
body * {
  color: inherit !important;
  font-family: inherit !important;
  line-height: inherit !important;
}
img {
  display: inline !important;
  max-width: 100%;
  height: auto;
  margin: 0.2em 0 !important;
  vertical-align: middle;
  page-break-before: auto !important;
  page-break-after: auto !important;
  break-before: auto !important;
  break-after: auto !important;
}
h1 {
  font-size: 1.35em !important;
  line-height: 1.35 !important;
  margin: 0 0 1em;
}
p {
  margin: 0.25em 0 !important;
}
</style>
</head>
<body>
<h1>]] .. xml_escape(title) .. [[</h1>
]] .. body_html .. [[
</body>
</html>]]

    return html
end

function Content.save_mp_article_html(settings, book, article, body_html)
    local dir,key=prepare_mp_article_cache(settings,book,article)
    book.cache_dir = dir
    local html=Content.render_mp_article_html(article,body_html,key)
    local path=Content.mp_article_path(settings,book,article)
    local saved=require('weread.lib.mp_cache_identity').write(dir,key,html)
    if not saved then error(require('weread.lib.plugin_util').tr('Could not save this article cache. The previous cache is kept.'),0) end
    return path
end

function Content.fetch_mp_article_html(client, settings, book, article, opts)
    opts = opts or {}
    Content.mp_article_path(settings,book,article) -- Validate the local binding before any request.
    local book_id = article.bookId
    if not book_id or book_id == "" then
        book_id = book.book_id or book.bookId
    end
    local referer = book_id and book_id ~= "" and WeRead.mp_reader_url(book_id) or "https://weread.qq.com/"
    local candidate_ids = {}
    local seen_ids = {}
    local function add_candidate(review_id)
        review_id = tostring(review_id or "")
        if review_id ~= "" and not seen_ids[review_id] then
            seen_ids[review_id] = true
            table.insert(candidate_ids, review_id)
        end
    end
    add_candidate(article.reviewId)
    for _, review_id in ipairs(article.reviewIds or {}) do
        add_candidate(review_id)
    end
    add_candidate(article.originalId)
    add_candidate(tostring(article.reviewId or ""):match("^MP_WXS_%d+_(.+)$"))

    local html, meta, used_review_id
    local attempts = {}
    local function fetch_candidates(prefix, request_opts)
        for candidate_index, review_id in ipairs(candidate_ids) do
            local ok, candidate_html, candidate_meta = pcall(function()
                return client:get_mp_content(review_id, {
                    referer = referer,
                    skip_mp_auth_headers = request_opts and request_opts.skip_mp_auth_headers,
                })
            end)
            if ok then
                table.insert(
                    attempts,
                    prefix .. tostring(candidate_index) .. ":" .. tostring(candidate_meta and candidate_meta.length or #(candidate_html or ""))
                )
                if candidate_html and not candidate_html:match("^%s*$") then
                    html = candidate_html
                    meta = candidate_meta
                    used_review_id = review_id
                    return true
                end
                meta = meta or candidate_meta
            else
                table.insert(attempts, prefix .. tostring(candidate_index) .. ":error")
            end
        end
        return false
    end

    fetch_candidates("")
    if not html or html:match("^%s*$") then
        logger.info("MP content empty, renewing cookie before retry")
        local renew_ok = pcall(function()
            return client:renew_cookie()
        end)
        table.insert(attempts, renew_ok and "renew:ok" or "renew:error")
        if renew_ok then
            fetch_candidates("renewed:", { skip_mp_auth_headers = true })
        end
    end

    local source_url = tostring(article.sourceUrl or "")
    if (not html or html:match("^%s*$")) and source_url:match("^https?://mp%.weixin%.qq%.com/") then
        local ok, source_html, source_meta = pcall(function()
            return client:get_public_text(source_url)
        end)
        if ok and source_html and not source_html:match("^%s*$") then
            html = source_html
            meta = source_meta
            used_review_id = "source_url"
        else
            table.insert(attempts, "source_url:error")
        end
    end
    local body = Content.extract_mp_body(html)
    if not body then
        local empty_response = not html or html:match("^%s*$") ~= nil
        logger.warn(
            "could not extract MP article body:",
            "reason=", empty_response and "empty_response" or "missing_body",
            "candidate_count=", tostring(#candidate_ids),
            "used_candidate=", used_review_id and "yes" or "no",
            "html_length=", tostring(meta and meta.length or #(html or "")),
            "content_type=", tostring(meta and meta.content_type or ""),
            "attempts=", table.concat(attempts, ","),
            "has_source_url=", source_url ~= "" and "yes" or "no"
        )
        if empty_response then
            error("Article content response is empty. See KOReader log for details.", 0)
        end
        error("Could not extract article body. See KOReader log for details.", 0)
    end
    local cache = settings:get("cache", {})
    if cache.download_mp_images then
        body = Content.download_mp_images_to_files(
            client, settings, book, article, body, opts.progress)
    else
        body = Content.strip_mp_images(body)
    end
    return Content.save_mp_article_html(settings, book, article, body)
end

return Content
