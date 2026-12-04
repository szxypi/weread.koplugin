-- Keep each saved file selectable: its local reading position belongs to that
-- file, including when a later download has recovered previously missing images.
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
function M.labels(rows)
    local counts,ordinals,labels,chapter_by_title={},{},{},{}
    local untitled=_('Untitled chapter')
    for _,entry in ipairs(rows) do
        local uid=entry.chapter_uid
        counts[uid]=(counts[uid] or 0)+1
        local title=entry.title~='' and entry.title or untitled
        local key=entry.book_version..':'..title
        local previous=chapter_by_title[key]
        if previous==nil then chapter_by_title[key]=uid
        elseif previous~=uid then chapter_by_title[key]=false end
    end
    for index,entry in ipairs(rows) do
        local copy_label
        if counts[entry.chapter_uid]>1 then
            ordinals[entry.chapter_uid]=(ordinals[entry.chapter_uid] or 0)+1
            copy_label='  ·  '..T(_('Copy %1'),tostring(ordinals[entry.chapter_uid]))
        end
        local label=entry.title~='' and entry.title or untitled
        -- A saved chapter may have no catalog position, even with a valid EPUB.
        if chapter_by_title[entry.book_version..':'..label]==false then
            label=T(_('Chapter ID %1'),entry.chapter_uid)..(copy_label or '')..'  ·  '..label
            copy_label=nil
        end
        label=label..'  ·  v'..tostring(entry.book_version)..(copy_label or '')
        label=label..'  ·  '..(entry.missing_images>0
            and T(_('%1 images unavailable'),tostring(entry.missing_images)) or _('No missing images'))
        labels[index]=label
    end
    return labels
end
return M
