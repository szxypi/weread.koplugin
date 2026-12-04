local M={}
local note_revision=28
local key='search_navigation_return_v1'

function M.action(host)
    local label=require('weread.lib.i18n').tr('Return to page before search')
    for _,item in ipairs(host:getMainMenuItems()) do
        if item.text==label then return item.callback end
    end
end

function M.departure(reader,scroll,keep_page)
    if not keep_page then
        reader.rolling:onGotoPage(2)
        require('ui/uimanager'):forceRePaint()
    end
    if scroll then
        reader.document.configurable.view_mode=1
        reader:handleEvent(require('ui/event'):new('SetViewMode','scroll'))
        reader.rolling:_gotoPos(reader.document:getCurrentPos()+71)
        reader.rolling.xpointer=reader.document:getXPointer()
        assert(reader.view.view_mode=='scroll')
    end
    if not reader.bookmark:isPageBookmarked() then reader.bookmark:toggleBookmark() end
    local host=reader.weread
    assert(host.library_db:putProfileState('mark_navigation_return_v1',{revision=note_revision}))
    assert(not M.action(host),'fixture inherited a previous search return')
    return {path=reader.document.file,xpointer=reader.rolling.xpointer,mode=reader.view.view_mode,
        page=reader.document:getCurrentPage(),pos=reader.document:getCurrentPos()}
end

function M.arrived(reader,origin,wait)
    origin.target=reader.document.file
    assert(origin.path~=origin.target,'the online search did not cross files')
    local host=reader.weread
    assert(M.action(host),'online search did not offer a return to the departure page')
    wait(function()
        local saved=host.library_db:getProfileState(key)
        return saved and saved.arrival and saved.arrival.path==origin.target
    end)
    assert(host.library_db:getProfileState('mark_navigation_return_v1').revision==note_revision)
    reader:onClose(false)
end

function M.pending(host,book_id)
    local book=assert(host.settings:get_book(book_id))
    return assert(book.pending_upload_position),assert(book.pending_upload_reason),assert(book.pending_upload_account)
end

function M.returned(reader,origin)
    local host=reader.weread
    assert(reader.document.file==origin.path and reader.rolling.xpointer==origin.xpointer
        and reader.bookmark:isPageBookmarked() and reader.view.view_mode==origin.mode,
        'search return did not restore the old file, text position, bookmark and reading mode')
    if origin.mode=='scroll' then
        assert(reader.document:getCurrentPos()==origin.pos,'search return lost the original scroll offset')
    else
        assert(reader.document:getCurrentPage()==origin.page,'search return opened the wrong page')
    end
    assert(not M.action(host) and not host.library_db:getProfileState(key).point,
        'a completed return may not be used again')
    assert(host.library_db:getProfileState('mark_navigation_return_v1').revision==note_revision)
    assert(require('weread.lib.local_export').in_local_resume(host))
    if origin.pending_book then
        local pending,reason,owner=M.pending(host,origin.pending_book)
        assert(require('weread.lib.progress_readback').same_intent(origin.pending_position,pending)
            and reason==origin.pending_reason and owner==origin.pending_owner,
            'return replaced the pending ordinary reading position')
    elseif origin.pending_native then
        local scope=assert(host.settings:get_auth_scope())
        local pending=require('weread.lib.native_direct_pending').read(host.library_db,host.settings,scope,
            origin.pending_native,function() return host.settings:auth_scope_matches(scope) end)
        assert(pending and pending.xpointer==origin.xpointer,'return replaced the pending native reading position')
    end
end

return M
