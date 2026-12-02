local M={}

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

function M.open(host,path,after_open)
    -- ReaderUI closes the outgoing document synchronously in switchDocument.
    host._local_export_departing_document=host.ui and host.ui.document
    local ok,err=pcall(host.openFile,host,path,after_open)
    host._local_export_departing_document=nil
    if not ok then error(err,0) end
end

return M
