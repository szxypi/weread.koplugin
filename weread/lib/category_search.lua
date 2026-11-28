-- Search the validated public hierarchy in display order. A worker only
-- returns match flags, so long shared parent names never fill the pipe.
local Search=require('weread.lib.shelf_search')
local Catalog=require('weread.lib.category_catalog')
local M={}
local INLINE_ROWS,INLINE_BYTES=128,64*1024

local function walk(data,labels,visit)
    local index=0
    local function scan(entries,path)
        for _,entry in ipairs(entries) do
            index=index+1
            if visit(entry,path,index)==false then return false end
            if #entry.children>0 and not scan(entry.children,{
                title=entry.title,parent=path,bytes=path.bytes+#entry.title+#' › ',
            }) then return false end
        end
        return true
    end
    local complete=scan(data.ranks,{title=labels.ranks,bytes=#labels.ranks})
        and scan(data.categories,{title=labels.categories,bytes=#labels.categories})
    return complete,index
end

local function path_text(path)
    if not path.parent then return path.title end
    return path_text(path.parent)..' › '..path.title
end

function M.needs_worker(data,labels)
    local bytes=0
    local complete=walk(data,labels,function(entry,path,index)
        bytes=bytes+#entry.title+path.bytes
        return index<=INLINE_ROWS and bytes<=INLINE_BYTES
    end)
    return not complete
end

function M.match(data,labels,query)
    local needle=Search.prepare(query)
    local terms=Search.terms(needle)
    local flags={}
    local fold=Search.cached_fold()
    walk(data,labels,function(entry,path,index)
        path.text=path.text or path_text(path)
        flags[index]=Search.matches({title=entry.title,author=path.text},needle,terms,fold) and '1' or '0'
    end)
    return table.concat(flags)
end

function M.rows(data,labels,flags,lazy)
    if type(flags)~='string' or #flags>Catalog.MAX_NODES or flags:find('[^01]') then return nil end
    local items={}
    local complete,count=walk(data,labels,function(entry,path,index)
        if index>#flags then return false end
        if flags:byte(index)==49 then
            local item={entry=entry}
            if lazy then
                item.text_func=function() return entry.title..'  ·  '..path_text(path) end
            else
                item.text=entry.title..'  ·  '..path_text(path)
            end
            items[#items+1]=item
        end
    end)
    return complete and count==#flags and items or nil
end

return M
