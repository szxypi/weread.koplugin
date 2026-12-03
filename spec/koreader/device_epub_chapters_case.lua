-- The standalone reader must follow KOReader's native TOC while disconnected.
return function(reader, UI, pump)
    local document, toc = reader.document, reader.toc
    local original = reader:getCurrentPage()
    local pointer = assert(document:getXPointer())
    local ticks = toc:getTocTicksFlattened(true)
    local function check(direction)
        local page = reader:getCurrentPage()
        if direction > 0 and document:getVisiblePageNumberCount() > 1 then page = page + 1 end
        local target
        if document:hasHiddenFlows() then
            local step = direction > 0 and document.getNextPage or document.getPrevPage
            local next_page = step(document, page)
            while next_page > 0 do
                if toc:isChapterStart(next_page) then target = next_page; break end
                next_page = step(document, next_page)
            end
        elseif direction > 0 then
            target = toc:getNextChapter(page)
        else
            target = toc:getPreviousChapter(page)
        end
        assert(reader.weread:onShowWeReadQuickMenu())
        local dialog = UI:getTopmostVisibleWidget()
        local button = assert(dialog:getButtonById(direction > 0 and 'next_chapter' or 'previous_chapter'))
        assert(button.enabled == (target ~= nil), 'chapter shortcut does not match the native TOC')
        if target then
            UI:forceRePaint()
            button:onTapSelectButton()
            pump(function() return reader:getCurrentPage() == target end, 'chapter shortcut missed the native TOC page')
        else
            UI:close(dialog)
        end
    end
    reader.rolling:onGotoPage(1)
    check(-1)
    check(1)
    check(-1)
    if #ticks > 0 then reader.rolling:onGotoPage(ticks[#ticks]) end
    check(1)
    reader.rolling:onGotoXPointer(pointer)
    pump(function() return reader:getCurrentPage() == original end, 'chapter checks did not restore the original page')
end
