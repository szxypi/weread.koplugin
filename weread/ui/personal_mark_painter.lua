-- Monochrome personal styles: preserve text while shading markers, and keep
-- straight/wavy strokes distinct. Coalesce overlaps before shading once.
local M={}
local function merge(rows)
    table.sort(rows,function(a,b)
        return a.y==b.y and (a.h==b.h and a.x<b.x or a.h<b.h) or a.y<b.y
    end)
    local merged={}
    for _i,row in ipairs(rows) do
        local last=merged[#merged]
        if last and last.y==row.y and last.h==row.h and row.x<=last.right then last.right=math.max(last.right,row.right)
        else merged[#merged+1]=row end
    end
    return merged
end
-- The geometry depends on the verified boxes and their styles, not on the
-- framebuffer. A page cache can therefore reuse it across repaints.
function M.prepare(boxes)
    local groups={[0]={},[1]={},[2]={},[3]={},[4]={}}
    for _,entry in ipairs(boxes) do
        local r,rows=entry.rect,groups[entry.record.style] or groups[0]
        rows[#rows+1]={x=r.x,right=r.x+r.w,y=r.y,h=r.h}
    end
    for kind=0,3 do groups[kind]=merge(groups[kind]) end
    if #groups[4]>0 then groups[4]=merge(groups[4]) end
    return groups
end
function M.paint(bb,boxes,style,prepared)
    local groups=prepared or M.prepare(boxes)
    for _i,r in ipairs(groups[1]) do bb:darkenRect(r.x,r.y,r.right-r.x,r.h,.18) end
    for _i,r in ipairs(groups[0]) do bb:paintRect(r.x,r.y+r.h-1,r.right-r.x,style.width,style.color) end
    for _i,r in ipairs(groups[3]) do
        local dash,gap=math.max(1,style.width*4),math.max(1,style.width*3)
        for x=r.x,r.right-1,dash+gap do
            bb:paintRect(x,math.max(r.y,r.y+r.h-1-2*style.width),math.min(dash,r.right-x),style.width,style.color)
        end
    end
    for _i,r in ipairs(groups[4]) do
        for x=r.x,r.right-1,style.width*3 do
            bb:paintRect(x,math.max(r.y,r.y+r.h-1-4*style.width),math.min(style.width,r.right-x),style.width,style.color)
        end
    end
    local step=style.wave_step or style.width
    for _i,r in ipairs(groups[2]) do
        local index=0
        for x=r.x,r.right-1,step do
            local phase=index%4;local rise=phase==3 and 1 or phase
            bb:paintRect(x,r.y+r.h-1-(2-rise)*step,math.min(step,r.right-x),style.width,style.color)
            index=index+1
        end
    end
end
return M
