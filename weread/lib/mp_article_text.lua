-- Read only the bounded body of an already verified saved article.
local Export=require('weread.lib.mp_export')
local M={}

local function epub_body(path)
    local members=require('weread.lib.source_archive').read(path,{
        mimetype=64,['META-INF/container.xml']=16*1024,['EPUB/package.opf']=256*1024,
        ['EPUB/article.xhtml']=Export.MAX_HTML,
    })
    if not members or members.mimetype~='application/epub+zip'
        or not members['META-INF/container.xml']:find('full-path="EPUB/package.opf"',1,true) then return end
    local package=members['EPUB/package.opf']
    local spine=package:match('<spine%s*>(.-)</spine>')
    if spine and spine:match('^%s*<itemref%s+idref="article"%s*/>%s*$')
        and package:find('<item id="article" href="article.xhtml" media-type="application/xhtml+xml"/>',1,true) then
        return members['EPUB/article.xhtml']
    end
end

local function html_body(path,size)
    local file=io.open(path,'rb')
    if not file then return end
    local raw=file:read(size+1)
    file:close()
    if raw and #raw==size then return raw end
end

function M.read(copy,stamp)
    local path=copy.path
    local info=require('libs/libkoreader-lfs').symlinkattributes(path)
    if not info or info.mode~='file' or info.size<1 or stamp(path)~=copy.stamp then return end
    local raw
    if path:match('%.html$') and info.size<=Export.MAX_HTML then
        raw=html_body(path,info.size)
    elseif path:match('%.epub$') and info.size<=Export.MAX_OUTPUT then
        raw=epub_body(path)
    end
    if not raw then return end
    local ok,text=pcall(Export.body_text,raw,require('util').htmlEntitiesToUtf8)
    if ok and stamp(path)==copy.stamp then return text end
end

return M
