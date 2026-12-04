-- Dispatch a touch at the book actually drawn by KOReader.
return function(view, book)
    local ui = require('ui/uimanager')
    ui:forceRePaint()
    for _,row in ipairs(view.layout) do
        for _,cell in ipairs(row) do
            if cell.book == book then
                local d = cell.dimen
                local pos = require('ui/geometry'):new{x=d.x+math.floor(d.w/2), y=d.y+math.floor(d.h/2)}
                ui:sendEvent(require('ui/event'):new('Gesture', {ges='tap', pos=pos}))
                return
            end
        end
    end
    error('the book has no visible tap target')
end
