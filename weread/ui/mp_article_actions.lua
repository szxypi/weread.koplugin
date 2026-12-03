-- Cache management remains usable offline; refresh delegates to the existing worker.
local Content=require('weread.lib.content')
local Downloads=require('weread.lib.mp_saved_article_store')
local Identity=require('weread.lib.mp_cache_identity')
local Versions=require('weread.lib.mp_cache_versions')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local UIManager=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local function close(host,key)
    local widget=host[key];host[key]=nil;if widget then UIManager:close(widget) end
end
local function own(host,key,widget)
    host[key]=widget
    if widget then
        local on_close=widget.onCloseWidget
        widget.onCloseWidget=function(instance,...)
            Open.cancel(host,instance)
            if host[key]==instance then host[key]=nil end
            if on_close then return on_close(instance,...) end
        end
    end
end
function M.cancel(host)
    require('weread.ui.mp_record_recovery').cancel(host)
    if host._mp_independent_versions then Open.cancel(host,host._mp_independent_versions) end
    for _i,key in ipairs({'_mp_refresh_confirmation','_mp_versions_menu','_mp_actions_menu','_mp_cache_picker'}) do close(host,key) end
end
local function scope(host,book)
    local id=book.book_id or book.bookId
    local record
    if host.settings.get_book then record=host.settings:get_book(id) else record=host.settings:get('books',{})[id] end
    return {account=host.library_db and host.library_db:accountKey() or false,epoch=host.discovery_epoch or 0,
        settings=host.settings,library=host.library_db or false,auth_epoch=host.settings:get('auth_epoch',0),
        ui=host.ui or false,
        document=host.ui and host.ui.document or false,file=host.ui and host.ui.document and host.ui.document.file or false,
        session=host._reader_session_gen or false,cache=host.settings.cache_dir or false,record=record and record.cache_dir or false,
        root=Content.book_resolved_dir(host.settings,id,book)}
end
local function current(host,owner,book,closed)
    if host._weread_suspended then return false end
    local now=scope(host,book)
    for key,value in pairs(owner) do
        if now[key]~=(key=='epoch' and closed and value+1 or value) then return false end
    end
    return true
end
local function source(host,book,article,complete)
    local key=Identity.key(book,article);if not key then return nil end
    local path,kind=Content.mp_article_cached_path(host.settings,book,article)
    local info=path and require('libs/libkoreader-lfs').symlinkattributes(path)
    if not info or info.mode~='file' then return nil end
    if complete and kind~='legacy' then
        local root=Content.book_resolved_dir(host.settings,book.book_id or book.bookId,book)
        if not Versions.current_readable(root,key,path) then return nil end
    end
    return {path=path,info=info,key=key,kind=kind}
end
local function unchanged(host,book,article,saved)
    local ok,now=pcall(source,host,book,article)
    return ok and now and now.path==saved.path and now.key==saved.key and Versions.same(now.info,saved.info)
end
local function failed(host) host:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.')) end

local function independent_history(host,book,article,owner,options)
    options=options or {}
    local view,receipt=options.view,options.receipt
    local function unavailable()
        if options.on_unavailable then return options.on_unavailable() end
        failed(host)
        return false
    end
    local id=book.book_id or book.bookId
    local key=Identity.key(book,article)
    local auth=host.settings.get_auth_scope and host.settings:get_auth_scope()
    if not auth or not owner.account or not key or not Versions.may_have_versions(owner.root,key) then
        return unavailable()
    end
    local function scoped(closed)
        return current(host,owner,book,closed) and host.settings:auth_scope_matches(auth)
            and Identity.key(book,article)==key and (not options.context_valid or options.context_valid(closed))
    end
    local function available()
        return Downloads.has(host.library_db,owner.account,id,key)
    end
    local picker=host._mp_cache_picker
    local page=picker and picker.page
    local token=view or picker or {}
    local function checking()
        return host._mp_independent_versions==token and host._mp_cache_picker==picker
            and (not picker or picker.page==page) and (not view or Popup.current(view,nil)) and scoped()
    end
    local function clear()
        if host._mp_independent_versions==token then host._mp_independent_versions=nil end
    end
    if host._mp_independent_versions then Open.cancel(host,host._mp_independent_versions) end
    host._mp_independent_versions=token
    return Open.start(host,token,checking,function()
        if not scoped() or not available() then return end
        local entries=Versions.list_independent(owner.root,key)
        if not entries or not receipt then return entries end
        local alternatives={}
        for _,entry in ipairs(entries) do
            if entry.path~=receipt.path or Open.stamp(entry.path)==receipt.stamp then
                alternatives[#alternatives+1]=entry
            end
        end
        return alternatives
    end,function(entries)
        clear()
        if not entries or #entries==0 then return unavailable() end
        local rows,menu={}
        local function menu_current()
            return host._mp_versions_menu==menu and (not view or Popup.current(view,menu))
        end
        for index,entry in ipairs(entries) do
            rows[index]={text=T(_('Version %1 · %2'),index,os.date('%Y-%m-%d %H:%M',entry.info.modification)),
                mandatory=_('Saved copy'),callback=function()
                    if not menu_current() or menu:getPageNumber(index)~=menu.page or not scoped() then return end
                    local function guard(closed)
                        if not scoped(closed) then return false end
                        if (closed or menu_current()) and Versions.matches_independent(entry) and available() then return true end
                        if closed and options.on_closed_failure then options.on_closed_failure() end
                        failed(host)
                        return false
                    end
                    return require('weread.ui.mp_record_recovery').open(host,book,article,entry.path,{
                        independent=entry,
                        context_valid=function() return guard(false) end,
                        open_file=function(selected)
                            if selected~=entry.path then failed(host);return false end
                            return require('weread.ui.mp_reader_saved').open_and_remember(host,book,article,selected,guard)
                        end,
                    })
                end}
        end
        close(host,'_mp_versions_menu');menu=host:showList(_('Saved versions'),rows,nil,{
            subtitle=options.subtitle or _('Current version unavailable. Choose a saved copy.'),
        });own(host,'_mp_versions_menu',menu)
        if menu and view and not Popup.show(view,menu,function() end) then close(host,'_mp_versions_menu') end
    end,{cleanup=clear,shelf_owner=view,max_bytes=512*1024,
        message=_('Checking saved article versions…\nTap or press a key to cancel.')})
end

function M.saved_versions(host,book,article,options)
    return independent_history(host,book,article,scope(host,book),options)
end

function M.open_catalog_offline(host,book,article,options)
    Open.cancel(host,options.view)
    local receipt=options.receipt
    local ok,saved=pcall(source,host,book,article,true)
    if ok and saved and (not receipt or saved.path==receipt.path and Open.stamp(saved.path)==receipt.stamp) then
        return require('weread.ui.mp_record_recovery').open(host,book,article,saved.path)
    end
    options.on_unavailable=function()
        if receipt then failed(host)
        else host:showOffline(_('Download article and read')) end
        return false
    end
    return M.saved_versions(host,book,article,options)
end

function M.refresh(host,book,article)
    local ok,saved=pcall(source,host,book,article)
    if not ok or not saved then failed(host);return false end
    local owner=scope(host,book)
    local dialog
    dialog=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
        text=T(_('Download a new version of this article?\n\n%1\n\nThe previous version, its reading position and notes are kept in Saved versions. No position or notes are copied into the new version.'),article.title or _('Article')),
        ok_text=_('Refresh article'),cancel_text=_('Cancel'),
        cancel_callback=function() if host._mp_refresh_confirmation==dialog then host._mp_refresh_confirmation=nil end end,
        ok_callback=function()
            if host._mp_refresh_confirmation~=dialog then return end
            close(host,'_mp_refresh_confirmation')
            if not current(host,owner,book) then return end
            if not unchanged(host,book,article,saved) then failed(host);return end
            require('weread.ui.mp_download').start(host,book,article,{preserve=true})
        end}
    close(host,'_mp_refresh_confirmation');own(host,'_mp_refresh_confirmation',dialog);UIManager:show(dialog);return true
end
function M.history(host,book,article)
    local owner=scope(host,book)
    local ok,saved=pcall(source,host,book,article,true)
    if not ok or not saved then return independent_history(host,book,article,owner) end
    local listed,entries=pcall(Versions.list,owner.root,saved.key)
    -- A legacy title cache may be the only saved version, or coexist with new ones.
    if not listed or not entries then
        if saved.kind=='legacy' then entries={} else return independent_history(host,book,article,owner) end
    end
    local legacy=Content.mp_article_legacy_path(host.settings,book,article)
    local catalog=book.mp_articles or (host.settings:get('books',{})[book.book_id or book.bookId] or {}).mp_articles
    local permitted=Identity.legacy_allowed(book,article,catalog,function(row)
        return Content.mp_article_legacy_path(host.settings,book,row)
    end)
    if permitted then
        for _i,path in ipairs({legacy,(legacy:gsub('%.html$','.epub'))}) do
            local info=require('libs/libkoreader-lfs').symlinkattributes(path)
            if info and info.mode=='file' then entries[#entries+1]={path=path,info=info,current=path==saved.path,legacy=true} end
        end
    end
    local rows,menu={}
    for index,entry in ipairs(entries) do
        rows[#rows+1]={text=T(_('Version %1 · %2'),index,os.date('%Y-%m-%d %H:%M',entry.info.modification)),
            mandatory=entry.current and _('Current cache') or entry.legacy and _('Legacy cache') or _('Previous cache'),callback=function()
                if host._mp_versions_menu~=menu or not current(host,owner,book) then return end
                local info=require('libs/libkoreader-lfs').symlinkattributes(entry.path)
                if Versions.same(info,entry.info) and (entry.legacy or Versions.contains(owner.root,saved.key,entry.path)) then
                    require('weread.ui.mp_record_recovery').open(host,book,article,entry.path)
                else failed(host) end
            end}
    end
    if #rows==0 then failed(host);return false end
    close(host,'_mp_versions_menu');menu=host:showList(_('Saved versions'),rows);own(host,'_mp_versions_menu',menu);return true
end
function M.show(host,book,article)
    local owner=scope(host,book);local menu
    local ok,saved=pcall(source,host,book,article,true)
    if not ok or not saved then return independent_history(host,book,article,owner) end
    local function action(fn)
        return function()
            if host._mp_actions_menu~=menu or not current(host,owner,book) then return end
            if not unchanged(host,book,article,saved) then failed(host);return end
            fn()
        end
    end
    local rows={
        {text=_('Read cached article'),callback=action(function() require('weread.ui.mp_record_recovery').open(host,book,article,saved.path) end)},
        {text=_('Refresh article'),callback=action(function() M.refresh(host,book,article) end)},
        {text=_('Saved versions'),callback=function()
            if host._mp_actions_menu==menu and current(host,owner,book) and Identity.key(book,article)==saved.key then
                M.history(host,book,article)
            end
        end},
        {text=_('Export cached article'),callback=action(function() host:showMPArticleExport(book,article) end)},
        {text=_('Clean article cache'),callback=action(function() require('weread.ui.mp_cache_cleanup').show(host,book,article) end)},
        {text=_('Recover reading records'),select_enabled=true,
            callback=action(function() require('weread.ui.mp_record_recovery').show(host,book,article,saved.path) end)},
    }
    close(host,'_mp_actions_menu');menu=host:showList(article.title or _('Article'),rows);own(host,'_mp_actions_menu',menu);return true
end
function M.list(host,book,articles)
    host:closeWeReadUI()
    local owner=scope(host,book);local rows,seen,menu={},{},nil
    local registered
    for index,article in ipairs(articles or {}) do
        if index>1000 then break end
        local ok,saved=pcall(source,host,book,article)
        local key=Identity.key(book,article)
        if key and not seen[key] then
            if (not ok or not saved) and Versions.may_have_versions(owner.root,key) then
                if not registered then
                    registered={}
                    local id=book.book_id or book.bookId
                    local groups=Downloads.list(host.library_db,owner.account,id)
                    for _,row in ipairs(groups and groups[id] and groups[id].articles or {}) do
                        local saved_key=Identity.key(book,row)
                        if saved_key then registered[saved_key]=true end
                    end
                end
            end
            local ordinary=ok and saved
            if ordinary or registered and registered[key] and Versions.may_have_versions(owner.root,key) then
                seen[key]=true
                local label=ordinary and (saved.kind=='legacy' and _('Legacy cache') or '') or _('Saved versions')
                rows[#rows+1]={text=article.title or _('Article'),mandatory=label,callback=function()
                    if host._mp_cache_picker==menu and current(host,owner,book) and Identity.key(book,article)==key then
                        M.show(host,book,article)
                    end
                end}
            end
        end
    end
    if #rows==0 then host:showInfo(_('No cached articles.'));return false end
    menu=host:showList(_('Article cache and versions'),rows);own(host,'_mp_cache_picker',menu);return true
end
return M
