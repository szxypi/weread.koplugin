local M={}
local resume_openers=setmetatable({},{__mode='k'})
local opened_files=setmetatable({},{__mode='k'})

function M.remember_opened(document,stamp)
    if document and document.provider=='crengine' and not opened_files[document] then
        opened_files[document]={path=document.file,stamp=stamp or require('weread.ui.cached_chapter_open').stamp(document.file)}
    end
end

function M.opened_stamp(document)
    local proof=document and opened_files[document]
    if proof and proof.path==document.file then return proof.stamp end
end

local function root(settings)
    local directory=settings.data_dir
    if type(directory)~='string' or directory=='' or directory:find('[%z%c]') then return end
    return directory:gsub('/+$','')..'/exports/'
end

function M.directory(settings,kind)
    local prefix=root(settings)
    return prefix and prefix..kind or nil
end

function M.kind(settings,path)
    local prefix=root(settings)
    if not prefix or type(path)~='string' or path:sub(1,#prefix)~=prefix then return end
    local kind=path:match('^([^/]+)/',#prefix+1)
    if kind=='notes' or kind=='articles' then return kind end
end

function M.open(host,path,after_open,options)
    -- ReaderUI closes the outgoing document synchronously in switchDocument.
    host._local_export_departing_document=host.ui and host.ui.document
    local ok,result=pcall(host.openFile,host,path,after_open,nil,nil,options)
    host._local_export_departing_document=nil
    if not ok then error(result,0) end
    return result
end

function M.in_local_resume(host)
    local document=host and host.ui and host.ui.document
    return document~=nil and host._local_resume_document==document
end

function M.claim_resume(host)
    local reader=host.ui
    local opener=reader and reader.after_open_callback
    local target=opener and resume_openers[opener]
    if not target or not reader.document or reader.document.file~=target.path then return false end
    resume_openers[opener]=nil
    host._local_resume_document=reader.document
    return true,target.unlinked
end

function M.open_resume(host,path,after_open,options,wrap_open)
    -- ReaderReady runs before this callback. Bind the local session to this
    -- exact ReaderUI opener so a later ordinary open of the same file is unaffected.
    local function landed(reader)
        if after_open and M.in_local_resume(reader and reader.weread) then return after_open(reader) end
    end
    -- A native chapter may also bind its verified cache receipt to this callback.
    local opener=wrap_open and wrap_open(landed) or landed
    resume_openers[opener]={path=path,unlinked=options and options.unlinked==true}
    local ok,result=pcall(M.open,host,path,opener,options)
    if not ok or result==false then resume_openers[opener]=nil end
    if not ok then error(result,0) end
    return result
end

return M
