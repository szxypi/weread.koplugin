-- Browse, search, and switch verified article copies in offline native ReaderUI.
require('setupkoenv')
local home = assert(os.getenv('KO_HOME'))
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths', {home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device = require('device')
require('document/canvascontext'):init(Device)
local Loader = require('pluginloader')
Loader.enabled_plugins, Loader.disabled_plugins, Loader.loaded_plugins = {}, {}, {}
for _, entry in ipairs(Loader:_discover()) do
    if entry.name == 'weread' then Loader:_load{entry} end
end
assert(#Loader.enabled_plugins == 1)
package.path = home..'/plugins/weread.koplugin/?.lua;'..package.path

local UI = require('ui/uimanager')
UI:setRunForeverMode()
local Reader = require('apps/reader/readerui')
assert(require('weread.lib.mock_environment').save{
    enabled=true,host='127.0.0.1',port=assert(tonumber(os.getenv('WEREAD_MOCK_PORT'))),
})
local Settings = require('weread.lib.settings')
local Content = require('weread.lib.content')
local Identity = require('weread.lib.mp_cache_identity')
local socket = require('socket')
local tr = require('weread.lib.i18n').tr
local Common = require('weread.ui.common')
Common.isNetworkOnline = function() return false end
Common.isNetworkConnected = Common.isNetworkOnline
Common.isNetworkLinkAvailable = Common.isNetworkOnline
local ffi = require('ffi')
ffi.cdef[[void *mmap(void *, size_t, int, int, int, long);]]
local shared = ffi.C.mmap(nil,4096,3,0x21,-1,0)
assert(shared~=ffi.cast('void *',-1))
local network = ffi.cast('unsigned int *',shared)
assert(dofile(assert(debug.getinfo(1,'S').source:match('^@(.*/)'))..'offline_network_guard.lua')())
require('weread.lib.client').request = function()
    network[0] = network[0] + 1
    error('offline article chooser attempted HTTP')
end

local settings = Settings:new()
assert(settings.mock_endpoint, 'isolated profile required')
local function pump(predicate)
    local deadline = socket.gettime()+20
    while not predicate() do
        assert(socket.gettime()<deadline,'offline reader deadline')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function open_reader_picker(host)
    UI:forceRePaint()
    assert(host:onShowWeReadQuickMenu())
    UI:forceRePaint()
    assert(UI:getTopmostVisibleWidget():getButtonById('downloaded_articles')):onTapSelectButton()
    pump(function() return host._mp_article_list_view end)
    return host._mp_article_list_view
end
local DownloadLibrary=require('weread.ui.download_library')
local function downloads(shelf)
    DownloadLibrary.show(shelf)
    pump(function() return shelf.shelf_view and not shelf._download_library_job end)
    local view=assert(shelf.shelf_view)
    view.on_settings()
    local options=assert(view._shelf_popup)
    local found=false
    for _,row in ipairs(options.buttons) do
        for _,button in ipairs(row) do
            if button.text==tr('Downloaded articles') then button.callback();found=true end
        end
    end
    assert(found,'download settings did not offer saved articles')
    pump(function() return not shelf._cached_chapter_open end)
    return view._shelf_popup,view
end
local function open_group(shelf,list,title)
    local row,index
    for i,item in ipairs(list.item_table) do
        if item.text==title then row,index=item,i;break end
    end
    assert(row,'the requested public-account group was not listed')
    list:onGotoPage(list:getPageNumber(index))
    list:onMenuSelect(row)
    pump(function() return not shelf._cached_chapter_open end)
    local group=assert(shelf._mp_article_list_view)
    assert(list._shelf_popup==group)
    return group
end
local function remember_location(name,reader,page)
    reader.rolling:onGotoPage(page)
    if not reader.bookmark:isPageBookmarked() then reader.bookmark:onToggleBookmark() end
    assert(reader:getCurrentPage()==page and reader.bookmark:isPageBookmarked())
    local output=assert(io.open(home..'/'..name..'-group-location','wb'))
    assert(output:write(reader.document.file,'\n',page,'\n',reader.document:getXPointer()))
    assert(output:close())
end
local function read_location(name)
    local input=assert(io.open(home..'/'..name..'-group-location','rb'))
    local path,page,pointer=input:read('*l','*l','*a')
    input:close()
    return {path=path,page=assert(tonumber(page)),pointer=assert(pointer)}
end
local function expect_location(expected)
    pump(function() return Reader.instance and Reader.instance.document.file==expected.path end)
    local reader=assert(Reader.instance)
    assert(reader:getCurrentPage()==expected.page and reader.document:isXPointerInCurrentPage(expected.pointer)
        and reader.bookmark:isPageBookmarked(),'the article did not restore the exact saved page and bookmark')
    return reader
end
local function adjacent_button(reader,direction)
    UI:forceRePaint()
    assert(reader.weread:onShowWeReadQuickMenu())
    UI:forceRePaint()
    local dialog=assert(UI:getTopmostVisibleWidget())
    local name=direction<0 and 'previous_saved_article' or 'next_saved_article'
    return assert(dialog:getButtonById(name),'the native reader did not offer adjacent downloaded articles'),dialog
end
local function follow_article(reader,direction,path)
    local button=adjacent_button(reader,direction)
    button:onTapSelectButton()
    pump(function() return Reader.instance and Reader.instance.document.file==path end)
    return Reader.instance
end
local function expect_adjacent_notice(reader,direction,message)
    local page,point=reader:getCurrentPage(),reader.document:getXPointer()
    local button=adjacent_button(reader,direction)
    button:onTapSelectButton()
    pump(function() local top=UI:getTopmostVisibleWidget();return top and top.text==tr(message) end)
    assert(Reader.instance==reader and reader:getCurrentPage()==page and reader.document:getXPointer()==point)
    UI:close(UI:getTopmostVisibleWidget())
end
local recovery_id='MP_WXS_990088'
local recovery_article={reviewId='independently-saved-article',title='合成旧版恢复文章'}
local recovery_old='article-0000000000000006.html'
local recovery_new='article-0000000000000007.html'
local recovery_epub_nonce='0000000000000005'
if os.getenv('WEREAD_TEST_REOPEN_ARTICLE_RECENT')=='1' then
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home)
    local shelf=assert(FM.instance.weread)
    local Store=require('weread.lib.mp_saved_article_store')
    local Open=require('weread.ui.cached_chapter_open')
    local account=shelf.library_db:accountKey()
    local recent=assert(Store.recent(shelf.library_db,account))
    assert(recent.book_id=='MP_WXS_990084','the most recent article was not persisted under its account')
    assert(shelf:openCachedHome())
    pump(function() return shelf.shelf_view and shelf.shelf_view._discovery_tab=='home' end)
    local function home_action()
        shelf:showHomeQuickSettings()
        local quick=assert(shelf._home_controls_menu)
        for _,row in ipairs(quick.item_table) do
            if row.text==tr('Continue the last downloaded article') then
                quick:onGotoPage(quick:getPageNumber(row.idx))
                return quick,row
            end
        end
        error('native Home has no action to resume the last downloaded article')
    end
    local function press_home()
        local quick,action=home_action()
        quick:onMenuSelect(action)
        assert(shelf._cached_chapter_open,'Home article verification did not start')
        return action
    end
    local home_view=shelf.shelf_view
    local dismissed=press_home()
    Open.cancel(shelf,home_view)
    dismissed.callback()
    assert(not Reader.instance and not shelf._cached_chapter_open and shelf.shelf_view==home_view)

    local key_reader=shelf.library_db.accountKey
    press_home()
    shelf.library_db.accountKey=function() return 'another-account' end
    pump(function() return not shelf._cached_chapter_open end)
    shelf.library_db.accountKey=key_reader
    assert(not Reader.instance and shelf.shelf_view==home_view)

    local function expect_home_refusal()
        pump(function() return not shelf._cached_chapter_open end)
        local notice=assert(UI:getTopmostVisibleWidget())
        assert(not Reader.instance and shelf.shelf_view and shelf.shelf_view._discovery_tab=='home'
            and notice.text==tr('The last downloaded article is unavailable. Choose an article from Downloaded articles.'))
        local persisted=assert(Store.recent(shelf.library_db,account))
        assert(persisted.key==recent.key and persisted.path==recent.path and persisted.stamp==recent.stamp)
        UI:close(notice)
    end
    local backup=recent.path..'.home-original'
    assert(os.rename(recent.path,backup))
    press_home()
    expect_home_refusal()
    assert(shelf.shelf_view==home_view and os.rename(backup,recent.path))
    assert(Store.remember(shelf.library_db,account,recent.book_id,recent.key,recent.path,Open.stamp(recent.path)))
    recent=assert(Store.recent(shelf.library_db,account))

    local close_ui,link=shelf.closeWeReadUI,shelf.isNetworkConnected
    shelf.isNetworkConnected=function() return true end
    shelf.closeWeReadUI=function(self)
        self.closeWeReadUI=close_ui
        close_ui(self)
        assert(os.rename(recent.path,backup))
        local input=assert(io.open(backup,'rb'))
        local output=assert(io.open(recent.path,'wb'))
        assert(output:write(input:read('*a')) and output:close() and input:close())
    end
    press_home()
    expect_home_refusal()
    shelf.isNetworkConnected=link
    assert(os.rename(backup,recent.path))
    assert(Store.remember(shelf.library_db,account,recent.book_id,recent.key,recent.path,Open.stamp(recent.path)))
    recent=assert(Store.recent(shelf.library_db,account))
    press_home()
    local imported=read_location('imported')
    assert(imported.path==recent.path)
    expect_location(imported)
    expect_adjacent_notice(Reader.instance,1,'You have reached the last downloaded article.')
    local articles=open_reader_picker(assert(Reader.instance.weread))
    assert(#articles.item_table==1 and articles.item_table[1].text=='合成已导入文章 CAFÉ',
        'the catalog-free reader lost its exact imported link after restart')
    Reader.instance:onClose(false)
    print('PASS: native Home resumes the most recent downloaded article after an offline restart and refuses canceled, foreign, missing and replaced copies')

    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    local home_preferences=shelf:homePreferences()
    home_preferences.shortcuts={'shelf','store','settings','article'}
    shelf.settings:set('home',home_preferences)
    shelf:showHome()
    UI:forceRePaint()
    local shortcut=assert(shelf.shelf_view._action_buttons[4])
    assert(shortcut.text==tr('Resume article'))
    shortcut:onTapSelectButton()
    expect_location(imported):onClose(false)
    print('PASS: configurable Home article shortcut resumes the same local position')

    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    local list=assert(downloads(shelf))
    local group=open_group(shelf,list,'合成离线公众号')
    local row=group.item_table[1]
    assert(row.text==tr('Continue the last downloaded article') and row.mandatory=='离线同名文章',
        'the group did not offer its own last downloaded article after restart')
    local evidence=os.getenv('WEREAD_EVIDENCE')
    if evidence then
        UI:forceRePaint()
        Device.screen:shot(evidence..'/mp-group-resume.png')
    end
    local first=read_location('first')
    local retained=assert(Store.recent(shelf.library_db,account,'MP_WXS_990081'))
    assert(retained.path==first.path and not Store.recent(shelf.library_db,'another-account',retained.book_id))
    local account_key=shelf.library_db.accountKey
    shelf.library_db.accountKey=function() return 'another-account' end
    group:onMenuSelect(row)
    assert(not Reader.instance and not shelf._cached_chapter_open)
    shelf.library_db.accountKey=account_key
    local function refuse(group_menu)
        group_menu:onMenuSelect(group_menu.item_table[1])
        pump(function() return not shelf._cached_chapter_open end)
        local notice=assert(UI:getTopmostVisibleWidget())
        assert(not Reader.instance and shelf._mp_article_list_view==group_menu and notice.text
            ==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
        UI:close(notice)
    end
    local id=retained.book_id
    local book=assert(shelf.settings:get_book(id))
    local other=book.mp_articles[1]
    local alternate=assert(Content.mp_article_cached_path(shelf.settings,book,other))
    assert(Store.remember(shelf.library_db,account,id,Identity.key(book,other),alternate,Open.stamp(alternate)))
    refuse(group)
    assert(Store.remember(shelf.library_db,account,id,retained.key,retained.path,retained.stamp))
    group:onMenuSelect(row)
    expect_location(first):onClose(false)

    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    list=assert(downloads(shelf))
    assert(list.item_table[1].mandatory==row.mandatory)
    group=open_group(shelf,list,tr('Public Account'))
    assert(#group.item_table==1 and group.item_table[1].text==tr('Continue the last downloaded article')
        and group.item_table[1].mandatory=='合成已导入文章 CAFÉ')
    group:onMenuSelect(group.item_table[1])
    expect_location(imported):onClose(false)

    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    list=assert(downloads(shelf))
    group=open_group(shelf,list,'合成离线公众号')
    backup=first.path..'.recent-original'
    local newer=assert(require('weread.lib.mp_cache_versions').resolve(book.cache_dir,retained.key))
    local newer_backup=newer..'.recent-hidden'
    assert(newer~=first.path and os.rename(newer,newer_backup))
    assert(os.rename(first.path,backup))
    refuse(group)
    local input=assert(io.open(backup,'rb'))
    local output=assert(io.open(first.path,'wb'))
    assert(output:write(input:read('*a')) and output:close() and input:close())
    refuse(group)
    assert(os.rename(backup,first.path) and os.rename(newer_backup,newer) and network[0]==0)
    print('PASS: both public accounts resume exact pages and bookmarks after restart; stale record, replacement, missing copy and account change refused')

    local adjacent_first=read_location('adjacent-first')
    local adjacent_second=read_location('adjacent-second')
    -- The current download is a newer version. The retained reader must
    -- still be able to navigate to the preceding article's own saved page.
    Reader:showReader(adjacent_second.path)
    local reopened=expect_location(adjacent_second)
    follow_article(reopened,-1,adjacent_first.path)
    expect_location(adjacent_first):onClose(false)
    assert(network[0]==0)
    print('PASS: fresh process navigates from a retained article to the preceding saved page and bookmark')

    local FS=require('libs/libkoreader-lfs')
    local damaged=read_location('damaged-article')
    local parent=assert(damaged.path:match('^(.*)/[^/]+$'))
    local selector=parent..'/current'
    local function read(path)
        local file=assert(io.open(path,'rb'));local raw=assert(file:read('*a'));assert(file:close());return raw
    end
    local function write(path,raw)
        local file=assert(io.open(path,'wb'));assert(file:write(raw));assert(file:close())
    end
    local function open_saved_versions(count)
        FM:showFiles(home)
        shelf=assert(FM.instance.weread)
        local recovery_book=assert(shelf.settings:get_book(recovery_id))
        local catalog=assert(shelf:showMPArticleList(recovery_book,recovery_book.mp_articles))
        local action
        for _,item in ipairs(catalog.item_table) do
            if item.text==tr('Article cache and versions') then action=item;break end
        end
        assert(action,'native article version management toolbar is missing')
        catalog:onGotoPage(catalog:getPageNumber(action.idx));catalog:onMenuSelect(action)
        local picker=assert(shelf._mp_cache_picker,'damaged current cache hid the saved article from version management')
        assert(#picker.item_table==1 and picker.item_table[1].text==recovery_article.title)
        picker:onMenuSelect(picker.item_table[1])
        pump(function() return not shelf._cached_chapter_open end)
        local versions_menu=assert(shelf._mp_versions_menu,'damaged current cache prevented choosing other saved versions')
        assert(#versions_menu.item_table==count,'invalid managed version leaked into the picker')
        assert(versions_menu.subtitle==tr('Current version unavailable. Choose a saved copy.'))
        assert(not Reader.instance,'damage automatically selected another version')
        return versions_menu,versions_menu.item_table[count]
    end
    assert(read(selector)=='truncated selector')
    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    local recovery_key=assert(Identity.key(assert(shelf.settings:get_book(recovery_id)),recovery_article))
    local unavailable=parent..'/'..recovery_new
    local original_receipt=assert(Open.stamp(unavailable))
    assert(Store.remember(shelf.library_db,account,recovery_id,recovery_key,unavailable,original_receipt))
    local moved=unavailable..'.moved'
    assert(os.rename(unavailable,moved))
    assert(shelf:openCachedHome())
    pump(function() return shelf.shelf_view and shelf.shelf_view._discovery_tab=='home' end)
    home_view=shelf.shelf_view
    local function home_versions(expected_stamp)
        press_home()
        pump(function() return not shelf._cached_chapter_open end)
        local menu=assert(shelf._mp_versions_menu,'Home did not offer saved versions of the unavailable article')
        assert(home_view._shelf_popup==menu and #menu.item_table==2 and not Reader.instance)
        assert(menu.subtitle==tr('Last read version unavailable. Choose a saved copy.'))
        assert(Store.recent(shelf.library_db,account).stamp==(expected_stamp or original_receipt))
        return menu,menu.item_table[2]
    end
    local home_menu,home_entry=home_versions()
    shelf.library_db.accountKey=function() return 'another-account' end
    home_entry.callback()
    assert(not Reader.instance)
    shelf.library_db.accountKey=key_reader
    UI:close(home_menu)
    home_entry.callback()
    assert(not Reader.instance and not home_view._shelf_popup)
    -- A byte-identical replacement at the failed receipt path must not
    -- become a recovery choice with the original file's reading data.
    write(unavailable,read(moved))
    home_menu,home_entry=home_versions()
    assert(Store.remember(shelf.library_db,account,recovery_id,recovery_key,damaged.path,Open.stamp(damaged.path)))
    home_entry.callback()
    assert(not Reader.instance and Store.recent(shelf.library_db,account).path==damaged.path)
    UI:close(home_menu)
    local selector_contents='weread-mp-current-v1\n'..recovery_new..'\n'
    write(selector,selector_contents)
    local original_body=read(moved)
    write(unavailable,original_body:sub(1,#original_body-16))
    local damaged_stamp=assert(Open.stamp(unavailable))
    assert(Store.remember(shelf.library_db,account,recovery_id,recovery_key,unavailable,damaged_stamp))
    home_menu=home_versions(damaged_stamp)
    UI:close(home_menu)
    assert(read(selector)==selector_contents)
    write(selector,'truncated selector')
    assert(Store.remember(shelf.library_db,account,recovery_id,recovery_key,unavailable,original_receipt))
    home_menu,home_entry=home_versions()
    local old_version=damaged.path..'.home-original'
    local close_home=shelf.closeWeReadUI
    shelf.closeWeReadUI=function(self)
        self.closeWeReadUI=close_home
        close_home(self)
        assert(os.rename(damaged.path,old_version))
        write(damaged.path,read(old_version))
    end
    home_menu:onMenuSelect(home_entry)
    local failure=assert(UI:getTopmostVisibleWidget())
    assert(not Reader.instance and shelf.shelf_view and shelf.shelf_view._discovery_tab=='home'
        and failure.text==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
    UI:close(failure)
    assert(os.rename(old_version,damaged.path))
    home_view=shelf.shelf_view
    home_menu,home_entry=home_versions()
    home_menu:onMenuSelect(home_entry)
    expect_location(damaged):onClose(false)
    assert(Store.recent(shelf.library_db,account).path==damaged.path and read(selector)=='truncated selector')
    assert(os.rename(moved,unavailable) and network[0]==0)
    print('PASS: Home offers same-article saved versions for a missing, unreadable, or replaced last copy and only resumes an explicit version with its original page and bookmark')

    do
        local items_per_page=G_reader_settings:readSetting('items_per_page')
        G_reader_settings:saveSetting('items_per_page',2)
        local function catalog_row()
            FM:showFiles(home)
            shelf=assert(FM.instance.weread)
            shelf.isNetworkLinkAvailable=Common.isNetworkLinkAvailable
            local channel=assert(shelf.settings:get_book(recovery_id))
            local catalog=assert(shelf:showMPArticleList(channel,{
                {title='合成目录第一篇',reviewId='catalog-recovery-filler-one'},
                {title='合成目录第二篇',reviewId='catalog-recovery-filler-two'},
                recovery_article,
                {title='合成目录第四篇',reviewId='catalog-recovery-filler-four'},
            }))
            catalog:onLeftButtonTap()
            catalog._shelf_popup.buttons[3][1].callback()
            local find=assert(catalog._shelf_popup)
            find:setInputText('合成')
            find.buttons[1][3].callback()
            local target=assert(catalog.item_table[3])
            assert(target.text==recovery_article.title)
            catalog.itemnumber=3
            catalog:onGotoPage(catalog:getPageNumber(3))
            catalog.itemnumber=nil
            assert(catalog.page>1 and target.idx==3 and catalog:getFocusItem().idx==target.idx)
            return catalog,target
        end
        local function catalog_versions(catalog,target)
            catalog:onMenuSelect(target)
            pump(function() return not shelf._cached_chapter_open end)
            local top=UI:getTopmostVisibleWidget()
            local versions_menu=assert(shelf._mp_versions_menu,'catalog row did not offer saved versions: '..tostring(top and top.text))
            assert(catalog._shelf_popup==versions_menu and #versions_menu.item_table==2 and not Reader.instance,
                'catalog recovery included another article or tried to select a copy')
            return versions_menu,versions_menu.item_table[2]
        end
        write(selector,selector_contents)
        local catalog,target=catalog_row()
        catalog:onMenuSelect(target)
        pump(function() return Reader.instance and Reader.instance.document.file==unavailable end)
        assert(not shelf._mp_versions_menu,'valid current copy asked for a version pick')
        Reader.instance:onClose(false)
        assert(os.rename(unavailable,moved))
        catalog,target=catalog_row()
        local last_read=assert(Store.recent(shelf.library_db,account))
        local page,focus,subtitle=catalog.page,catalog:getFocusItem().idx,catalog.subtitle
        local saved,entry=catalog_versions(catalog,target)
        assert(read(selector)==selector_contents)
        UI:close(saved);entry.callback()
        assert(shelf._mp_article_list_view==catalog and catalog.page==page and catalog:getFocusItem().idx==focus
            and catalog.subtitle==subtitle and not Reader.instance and not catalog._shelf_popup
            and Store.recent(shelf.library_db,account).stamp==last_read.stamp,'dismissal changed catalog or latest read receipt')
        assert(os.rename(moved,unavailable))

        catalog,target=catalog_row()
        assert(os.rename(unavailable,moved));write(unavailable,read(moved))
        catalog:onMenuSelect(target)
        assert(shelf._cached_chapter_open,'historical verification blocked the catalog thread')
        catalog:onFirstPage();catalog:onGotoPage(page)
        assert(not shelf._cached_chapter_open and not shelf._mp_versions_menu and not Reader.instance,
            'returning to an old page revived its scan')
        local _,retired=catalog_versions(catalog,target)
        catalog:onFirstPage();catalog:onGotoPage(page);retired.callback()
        assert(not Reader.instance and not catalog._shelf_popup,'returning to an old page reactivated its picker')
        catalog:onMenuSelect(target)
        assert(shelf._cached_chapter_open)
        catalog:onMenuSelect(catalog.item_table[4])
        local offline_notice=assert(UI:getTopmostVisibleWidget())
        assert(not shelf._cached_chapter_open and not shelf._mp_versions_menu and not shelf.mp_download_job and not Reader.instance
            and offline_notice.text:find(tr('No network connection. Please connect Wi-Fi and try again.'),1,true),
            'a catalog article with no download tried to open or connect offline')
        UI:close(offline_notice)
        catalog:onFirstPage()
        shelf.isNetworkLinkAvailable=function() return true end
        local download,handed_off=shelf.downloadMPArticleAndRead
        shelf.downloadMPArticleAndRead=function(_self,_book,article,options)
            handed_off=article.reviewId=='catalog-recovery-filler-one' and options.source==catalog
        end
        catalog:onMenuSelect(catalog.item_table[1])
        shelf.isNetworkLinkAvailable=Common.isNetworkLinkAvailable
        shelf.downloadMPArticleAndRead=download
        assert(handed_off and not shelf._cached_chapter_open,'connected catalog did not keep its download action')
        assert(os.rename(moved,unavailable))
        write(unavailable,original_body:sub(1,#original_body-16))
        catalog,target=catalog_row()
        saved,entry=catalog_versions(catalog,target)
        shelf.library_db.accountKey=function() return 'another-account' end
        entry.callback()
        assert(not Reader.instance,'changed account opened an unrelated saved version')
        shelf.library_db.accountKey=key_reader
        UI:close(saved)

        saved,entry=catalog_versions(catalog,target)
        local previous_file=damaged.path..'.catalog-original'
        local close_catalog=shelf.closeWeReadUI
        shelf.closeWeReadUI=function(self)
            self.closeWeReadUI=close_catalog
            close_catalog(self)
            assert(os.rename(damaged.path,previous_file))
            write(damaged.path,read(previous_file))
        end
        saved:onMenuSelect(entry)
        local notice=assert(UI:getTopmostVisibleWidget())
        local restored=assert(shelf._mp_article_list_view,'late refusal lost the article catalog')
        assert(not Reader.instance and restored~=catalog and restored.page==page and restored:getFocusItem().idx==focus
            and restored.subtitle==subtitle and notice.text==tr('The saved article changed or is unavailable. Reopen its article list and try again.')
            and Store.recent(shelf.library_db,account).stamp==last_read.stamp,'a late replacement disturbed the catalog or receipt')
        UI:close(notice)
        assert(os.rename(previous_file,damaged.path))
        saved,entry=catalog_versions(restored,restored.item_table[focus])
        saved:onMenuSelect(entry)
        expect_location(damaged):onClose(false)
        assert(read(selector)==selector_contents and Store.recent(shelf.library_db,account).path==damaged.path and network[0]==0)
        write(unavailable,original_body)
        write(selector,'truncated selector')
        if items_per_page then G_reader_settings:saveSetting('items_per_page',items_per_page)
        else G_reader_settings:delSetting('items_per_page') end
        print('PASS: offline catalog rows preserve filters and page, refuse replaced or cross-account copies, and open only the explicitly selected saved version')
    end

    local versions_menu,entry=open_saved_versions(3)
    local original_account_key=shelf.library_db.accountKey
    shelf.library_db.accountKey=function() return 'another-account' end
    entry.callback()
    assert(not Reader.instance,'stale version escaped its account')
    shelf.library_db.accountKey=original_account_key
    UI:close(versions_menu);entry.callback()
    assert(not Reader.instance,'closed version picker reopened a file')

    versions_menu,entry=open_saved_versions(3)
    local original_version=damaged.path..'.original'
    assert(os.rename(damaged.path,original_version));write(damaged.path,read(original_version))
    versions_menu:onMenuSelect(entry)
    assert(not Reader.instance,'replaced version reopened saved reading records')
    assert(os.rename(original_version,damaged.path));UI:close(UI:getTopmostVisibleWidget())

    versions_menu,entry=open_saved_versions(3)
    local close_we_read=shelf.closeWeReadUI
    shelf.closeWeReadUI=function(self)
        self.closeWeReadUI=close_we_read
        close_we_read(self)
        assert(os.rename(damaged.path,original_version));write(damaged.path,read(original_version))
    end
    versions_menu:onMenuSelect(entry)
    assert(not Reader.instance,'a version replaced during the last UI handoff acquired the old reading page')
    assert(os.rename(original_version,damaged.path));UI:close(UI:getTopmostVisibleWidget())

    versions_menu,entry=open_saved_versions(3)
    versions_menu:onMenuSelect(entry)
    expect_location(damaged):onClose(false)
    assert(read(selector)=='truncated selector')

    local current_path=parent..'/'..recovery_new
    write(selector,selector_contents)
    local body=read(current_path)
    write(current_path,body:sub(1,#body-16))
    versions_menu,entry=open_saved_versions(2)
    versions_menu:onMenuSelect(entry)
    expect_location(damaged):onClose(false)
    assert(read(selector)==selector_contents and read(current_path)==body:sub(1,#body-16))

    assert(os.remove(current_path))
    versions_menu,entry=open_saved_versions(2)
    versions_menu:onMenuSelect(entry)
    expect_location(damaged):onClose(false)
    assert(read(selector)==selector_contents and not FS.symlinkattributes(current_path))

    assert(os.remove(selector))
    versions_menu=open_saved_versions(2)
    versions_menu:onMenuSelect(versions_menu.item_table[1])
    expect_location(read_location('damaged-article-epub')):onClose(false)
    assert(not FS.symlinkattributes(selector) and network[0]==0,'explicit saved version changed current or fetched data')
    print('PASS: corrupt or absent current selection opens only an explicit intact previous article, with its exact native page and bookmark')
    do
        FM:showFiles(home)
        shelf=assert(FM.instance.weread)
        local recovery_book=assert(shelf.settings:get_book(recovery_id))
        local key=Identity.key(recovery_book,recovery_article)
        local function remember_missing(replace)
            write(current_path,body)
            local stamp=assert(Open.stamp(current_path))
            assert(Store.remember(shelf.library_db,account,recovery_id,key,current_path,stamp))
            local saved_path=current_path..'.unavailable'
            assert(os.rename(current_path,saved_path))
            if replace then write(current_path,read(saved_path)) end
            assert(os.remove(saved_path))
            return stamp
        end
        local missing_stamp=remember_missing()
        local former_size=G_reader_settings:readSetting('items_per_page')
        G_reader_settings:saveSetting('items_per_page',2)
        local accounts=assert(downloads(shelf))
        local function continue_row(list_owner)
            local action=list_owner.item_table[1]
            assert(action.text==tr('Continue the last downloaded article') and action.mandatory==recovery_article.title,
                'downloaded articles hid the latest receipt despite independently readable versions')
            return action
        end
        local function alternatives(list_owner)
            list_owner:onMenuSelect(continue_row(list_owner))
            pump(function() return not shelf._cached_chapter_open end)
            local picker=assert(shelf._mp_versions_menu,'the downloaded-article Continue row did not offer saved versions')
            assert(list_owner._shelf_popup==picker and #picker.item_table==2 and not Reader.instance)
            return picker
        end
        local function search_accounts(list_owner)
            assert(list_owner:onLeftButtonTap())
            local dialog=assert(list_owner._shelf_popup)
            dialog:setInputText('离线同名')
            dialog.buttons[1][2].callback()
            pump(function() return not shelf._cached_chapter_open end)
            UI:close(assert(list_owner._shelf_popup))
        end
        search_accounts(accounts)
        local versions_list=alternatives(accounts)
        local retired=versions_list.item_table[1]
        UI:close(versions_list);retired.callback()
        assert(not Reader.instance and not accounts._shelf_popup and Store.recent(shelf.library_db,account).stamp==missing_stamp)
        accounts:onMenuSelect(continue_row(accounts))
        assert(shelf._cached_chapter_open)
        accounts:onNextPage();accounts:onFirstPage()
        assert(not shelf._cached_chapter_open and not accounts._shelf_popup,'a previous page kept its history scan')
        versions_list=alternatives(accounts)
        versions_list:onMenuSelect(versions_list.item_table[1])
        local archived=read_location('damaged-article-epub')
        expect_location(archived):onClose(false)

        FM:showFiles(home)
        shelf=assert(FM.instance.weread)
        missing_stamp=remember_missing(true)
        assert(Store.remember(shelf.library_db,account,retained.book_id,retained.key,first.path,Open.stamp(first.path)))
        local other_recent=assert(Store.recent(shelf.library_db,account))
        accounts=assert(downloads(shelf))
        search_accounts(accounts)
        local publisher=open_group(shelf,accounts,recovery_book.title)
        assert(#publisher.item_table==1 and continue_row(publisher))
        local parent_page,parent_focus=accounts.page,accounts:getFocusItem().idx
        versions_list=alternatives(publisher)
        shelf.library_db.accountKey=function() return 'another-account' end
        versions_list:onMenuSelect(versions_list.item_table[1])
        shelf.library_db.accountKey=key_reader
        assert(not Reader.instance and Store.recent(shelf.library_db,account).stamp==other_recent.stamp)
        UI:close(versions_list)

        versions_list=alternatives(publisher)
        local saved_archive=archived.path..'.continue-original'
        local close_downloads=shelf.closeWeReadUI
        shelf.closeWeReadUI=function(self)
            self.closeWeReadUI=close_downloads
            close_downloads(self)
            assert(os.rename(archived.path,saved_archive));write(archived.path,read(saved_archive))
        end
        versions_list:onMenuSelect(versions_list.item_table[1])
        local notice=assert(UI:getTopmostVisibleWidget())
        local parent_list=assert(shelf.shelf_view._shelf_popup)
        local restored=assert(parent_list._shelf_popup)
        assert(not Reader.instance and restored==shelf._mp_article_list_view and restored~=publisher
            and parent_list.page==parent_page and parent_list:getFocusItem().idx==parent_focus
            and restored:getFocusItem().entry.text==tr('Continue the last downloaded article')
            and notice.text==tr('The saved article changed or is unavailable. Reopen its article list and try again.')
            and Store.recent(shelf.library_db,account).stamp==other_recent.stamp
            and Store.recent(shelf.library_db,account,recovery_id).stamp==missing_stamp,
            'a late same-byte swap changed the Downloads list or either recent receipt')
        UI:close(notice)
        assert(os.rename(saved_archive,archived.path))
        UI:close(restored)
        assert(parent_list:onLeftButtonTap())
        local search_dialog=assert(parent_list._shelf_popup)
        assert(search_dialog:getInputText()=='离线同名','late refusal lost the previous Downloads search')
        UI:close(search_dialog)
        restored=open_group(shelf,parent_list,recovery_book.title)
        versions_list=alternatives(restored)
        versions_list:onMenuSelect(versions_list.item_table[2])
        expect_location(damaged):onClose(false)
        assert(network[0]==0 and not FS.symlinkattributes(selector)
            and Store.recent(shelf.library_db,account,recovery_id).path==damaged.path)
        if former_size then G_reader_settings:saveSetting('items_per_page',former_size)
        else G_reader_settings:delSetting('items_per_page') end
        print('PASS: both Downloads Continue rows recover explicit versions offline, preserve publisher scope and restore menus after a late replacement')
    end
    os.exit(0)
end
settings:set('account', {user_vid='900000',login_method='qr'})
settings:set('sync', {pull_on_open=false,upload_on_close=false,upload_interval_minutes=0})
settings:set('read_report', {enabled=false})
local cache = settings:get('cache')
cache.auto_prefetch_next_chapter = false
settings:set('cache', cache)

local book = {book_id='MP_WXS_990081',title='合成离线公众号'}
local a = {reviewId='offline-a',title='离线同名文章',createTime=1700000000}
local b = {reviewId='offline-b',title='离线同名文章',createTime=1800000000}
local missing = {reviewId='offline-missing',title='未下载合成文章'}
local legacy = {reviewId='offline-legacy',title='独立旧文章'}
local conflict = {reviewId='offline-conflict',title='冲突旧文章'}
local conflict_two = {reviewId='offline-conflict-2',title=conflict.title}
book.mp_articles = {a,b,missing,legacy,conflict,conflict_two}
book.cache_dir = Content.book_resolved_dir(settings,book.book_id,book)
local other = {book_id='MP_WXS_990082',title='其他合成公众号',mp_articles={a}}
other._library_account_key=require('weread.lib.crypto').sha256_hex('weread-library:900007'):sub(1,20)
other.cache_dir = Content.book_resolved_dir(settings,other.book_id,other)
local unowned={book_id='MP_WXS_990083',title='无法确认归属的旧公众号',mp_articles={a}}
unowned.cache_dir=Content.book_resolved_dir(settings,unowned.book_id,unowned)
settings:set('books', {[book.book_id]=book,[other.book_id]=other,[unowned.book_id]=unowned})
settings:flush()

local function save(owner, article, text)
    local key = assert(Identity.key(owner,article))
    local body = string.rep('<p>'..text..' visible on the native ReaderUI.</p>',100)
    local ok, path = Identity.write(owner.cache_dir,key,Content.render_mp_article_html(article,body,key,'0000000000000001'))
    assert(ok)
    return path
end
local function write(path, raw)
    local file = assert(io.open(path,'wb'))
    assert(file:write(raw))
    assert(file:close())
end
local function bytes(path)
    local file=assert(io.open(path,'rb'))
    local body=file:read('*a');file:close();return body
end
local function check_replaced_current_article(instance,index)
    local owner=instance.weread
    local document=instance.document
    local path,page,point=document.file,instance:getCurrentPage(),document:getXPointer()
    local existing=open_reader_picker(owner)
    assert(existing.item_table[index].mandatory==tr('Currently reading'))
    local backup=path..'.open-article-backup'
    assert(os.rename(path,backup))
    write(path,bytes(backup))
    local function refused(menu)
        menu:onGotoPage(menu:getPageNumber(index))
        local menu_page=menu.page
        menu:onMenuSelect(menu.item_table[index])
        pump(function() return not owner._cached_chapter_open end)
        local notice=UI:getTopmostVisibleWidget()
        local kept=owner._mp_article_list_view==menu and menu.page==menu_page and notice and notice.text
            ==tr('The saved article changed or is unavailable. Reopen its article list and try again.')
        if kept then UI:close(notice) end
        if owner._mp_article_list_view==menu then UI:close(menu) end
        return kept
    end
    local existing_refused=refused(existing)
    local fresh=open_reader_picker(owner)
    local labelled=fresh.item_table[index].mandatory==tr('Currently reading')
    local fresh_refused=refused(fresh)
    assert(os.rename(backup,path))
    assert(existing_refused and not labelled and fresh_refused and Reader.instance==instance
        and instance.document==document and instance:getCurrentPage()==page and document:getXPointer()==point,
        'the saved article chooser accepted a replacement at the open article path')
end
local path_a = save(book,a,'SYNTHETIC FIRST ARTICLE')
local path_b = save(book,b,'SYNTHETIC SECOND ARTICLE')
save(other,a,'SYNTHETIC OTHER PUBLIC ACCOUNT')
save(unowned,a,'SYNTHETIC UNKNOWN PUBLIC ACCOUNT')
write(Content.mp_article_legacy_path(settings,book,legacy),'<html><body>Legacy article</body></html>')
write(Content.mp_article_legacy_path(settings,book,conflict),'<html><body>Ambiguous legacy copy</body></html>')

local reader = Reader:new{dimen=Device.screen:getSize(),document=require('document/documentregistry'):openDocument(path_a)}
UI:show(reader)
local host = assert(reader.weread)
assert(host:detectWeReadBook()==book.book_id and reader.document:getPageCount()>4)
while UI:getTopmostVisibleWidget() ~= reader do UI:close(assert(UI:getTopmostVisibleWidget())) end
reader.rolling:onGotoPage(4)
local page = reader:getCurrentPage()
local function same_document()
    assert(Reader.instance==reader and reader.document.file==path_a and reader:getCurrentPage()==page,
        'offline article choice lost the current page')
end
local function wait_list()
    pump(function() return host._mp_article_list_view end)
    local menu = assert(host._mp_article_list_view)
    local rows = menu.item_table
    assert(menu.subtitle==tr('Only downloaded articles') and #rows==3, 'unexpected offline rows or actions')
    assert(rows[1].text==a.title and rows[2].text==b.title and rows[3].mandatory==tr('Legacy cache'),
        'offline article identities or legacy label changed')
    assert(rows[1].mandatory==tr('Currently reading') and rows[2].mandatory==tr('Cached'),
        'the open article was not distinguished from its same-title neighbor')
    return menu
end
local function quick_list()
    assert(host:onShowWeReadQuickMenu())
    local quick = assert(UI:getTopmostVisibleWidget())
    assert(not quick:getButtonById('next_chapter'))
    UI:forceRePaint()
    assert(quick:getButtonById('downloaded_articles')):onTapSelectButton()
    return wait_list()
end
local menu = quick_list()
UI:forceRePaint()
menu:onLeftButtonTap()
local filter = assert(menu._shelf_popup)
assert(#filter.buttons==3 and filter.buttons[1][1].text==tr('Find article titles'))
filter.buttons[1][1].callback()
local input = assert(menu._shelf_popup)
local stale = menu.item_table[2]
input:setInputText(legacy.title)
input.buttons[1][3].callback()
assert(#menu.item_table==1 and menu.item_table[1].text==legacy.title)
stale.callback()
same_document()
UI:close(menu)
same_document()

menu = quick_list()
local account_key = host.library_db.accountKey
host.library_db.accountKey = function() return 'different-offline-account' end
menu.item_table[2].callback()
host.library_db.accountKey = account_key
same_document()
menu:onMenuSelect(menu.item_table[1])
pump(function() return not host._cached_chapter_open end)
assert(not host._mp_article_list_view)
same_document()
check_replaced_current_article(reader,1)

menu = quick_list()
local list_page = menu.page
assert(os.rename(path_b,path_b..'.unavailable'))
menu:onMenuSelect(menu.item_table[2])
pump(function() return not host._cached_chapter_open end)
same_document()
assert(host._mp_article_list_view==menu and menu.page==list_page and UI:getTopmostVisibleWidget()~=menu)
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(path_b..'.unavailable',path_b))
UI:close(menu)

menu = quick_list()
local original = assert(io.open(path_b,'rb'))
write(path_b..'.replacement',original:read('*a'))
original:close()
assert(os.rename(path_b..'.replacement',path_b))
menu:onMenuSelect(menu.item_table[2])
pump(function() return not host._cached_chapter_open end)
same_document()
assert(host._mp_article_list_view==menu and UI:getTopmostVisibleWidget()~=menu)
UI:close(UI:getTopmostVisibleWidget())
UI:close(menu)

G_reader_settings:saveSetting('end_document_action','next_file')
host.startReaderAdjacent = function() error('article entered the ordinary chapter navigator') end
host.ensureChaptersLoaded = host.startReaderAdjacent
host:cacheMPArticles(book.book_id,{})
assert(reader.status:onEndOfBook())
pump(function() return not host._cached_chapter_open end)
assert(UI:getTopmostVisibleWidget().text==tr('No downloaded articles.') and not host._mp_article_list_view)
UI:close(UI:getTopmostVisibleWidget())
same_document()
host:cacheMPArticles(book.book_id,book.mp_articles)
assert(reader.status:onEndOfBook())
menu = wait_list()
menu:onMenuSelect(menu.item_table[2])
pump(function() return Reader.instance and Reader.instance~=reader and Reader.instance.document.file==path_b end)
local selected = Reader.instance
local text = selected.document:getTextFromXPointer('/html/body') or selected.document:getTextFromXPointer('/body')
assert(text and text:find('SYNTHETIC SECOND ARTICLE',1,true) and not text:find('SYNTHETIC FIRST ARTICLE',1,true))
assert(network[0]==0 and not selected.weread._mp_article_list_view)
selected.rolling:onGotoPage(4)
local last_article_pointer=selected.document:getXPointer()
print('PASS: native offline MP quick menu, title search, stale row and missing-cache guards, and end-of-article handoff')

do
    local evidence=os.getenv('WEREAD_EVIDENCE')
    if evidence then
        local _,quick=adjacent_button(selected,-1)
        Device.screen:shot(evidence..'/mp-adjacent-article-menu.png')
        UI:close(quick)
    end
    local first=follow_article(selected,-1,path_a)
    remember_location('adjacent-first',first,5)
    expect_adjacent_notice(first,-1,'You have reached the first downloaded article.')
    local button,closed=adjacent_button(first,1)
    UI:close(closed)
    button:onTapSelectButton()
    for _i=1,15 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    assert(Reader.instance==first and not first.weread._cached_chapter_open,'a closed quick menu started article navigation')
    local Open=require('weread.ui.cached_chapter_open')
    local start=Open.start
    local function intercept(verify)
        local completed=false
        Open.start=function(plugin,owner,current,task,done,options)
            assert(plugin==first.weread and owner==first.document)
            return start(plugin,owner,current,task,function(result)
                assert(result and result.target.copy.path==path_b)
                completed=true
                return verify(function() return done(result) end)
            end,options)
        end
        return function() Open.start=start;assert(completed,'the adjacent verification was not exercised') end,
            function() return completed and not first.weread._cached_chapter_open end
    end
    local changed='The saved article changed or is unavailable. Reopen its article list and try again.'
    for _,replace in ipairs({false,true}) do
        local backup=path_b..'.adjacent-original'
        local finish=intercept(function(complete)
            assert(os.rename(path_b,backup))
            if replace then write(path_b,bytes(backup)) end
            return complete()
        end)
        expect_adjacent_notice(first,1,changed)
        finish()
        assert(os.rename(backup,path_b))
    end
    local before_page,point=first:getCurrentPage(),first.document:getXPointer()
    local finish,retired=intercept(function(complete)
        local library=first.weread.library_db
        local key=library.accountKey
        library.accountKey=function() return 'different-account' end
        complete()
        library.accountKey=key
    end)
    button=adjacent_button(first,1)
    button:onTapSelectButton()
    pump(retired)
    finish()
    assert(Reader.instance==first and first:getCurrentPage()==before_page and first.document:getXPointer()==point,
        'changing the account during adjacent verification displaced the article')
    selected=follow_article(first,1,path_b)
    remember_location('adjacent-second',selected,4)
    assert(selected.document:isXPointerInCurrentPage(last_article_pointer))
    local seen=require('weread.lib.mp_saved_article_store').recent(selected.weread.library_db,
        selected.weread.library_db:accountKey(),book.book_id)
    assert(seen and seen.path==path_b,'switching did not update the public-account resume record')
    local reference=read_location('adjacent-first')
    follow_article(selected,-1,path_a)
    expect_location(reference)
    selected=follow_article(Reader.instance,1,path_b)
    expect_location(read_location('adjacent-second'))
    print('PASS: offline MP previous and next saved articles follow the picker and preserve file-specific pages and bookmarks')
end

local refreshed=assert(selected.weread)
local downloads_store=require('weread.lib.mp_saved_article_store')
local imports_store=require('weread.lib.mp_link_store')
local owner=assert(refreshed.library_db:accountKey())
local retained={bookId=book.book_id,reviewId=book.book_id..'_link',title='仅精确链接登记的文章'}
local retained_path=save(book,retained,'SYNTHETIC REGISTERED IMPORT')
local ambiguous={reviewId='registry-legacy-ambiguity',title=legacy.title}
assert(downloads_store.record(refreshed.library_db,owner,book,b,Identity.key(book,b)))
assert(downloads_store.record(refreshed.library_db,owner,book,ambiguous,Identity.key(book,ambiguous)))
assert(imports_store.add(refreshed.library_db,owner,book.book_id,retained.reviewId,retained.title))
refreshed:cacheMPArticles(book.book_id,{a,legacy,conflict,conflict_two},{latest=true})
local registered_list=open_reader_picker(refreshed)
assert(#registered_list.item_table==3 and registered_list.item_table[1].text==a.title
    and registered_list.item_table[2].text==b.title and registered_list.item_table[3].text==retained.title,
    'latest-only catalog lost a registered article or accepted an ambiguous title')
assert(registered_list.item_table[2].mandatory==tr('Currently reading'),
    'an open article found only in the download registry was not marked')
registered_list:onMenuSelect(registered_list.item_table[3])
assert(refreshed._cached_chapter_open, 'registered selection did not start a local recheck')
pump(function() return not refreshed._cached_chapter_open end)
local next_widget=UI:getTopmostVisibleWidget()
assert(not next_widget.text or Reader.instance.document.file==retained_path, next_widget.text)
pump(function() return Reader.instance and Reader.instance.document.file==retained_path end)
local retained_reader=Reader.instance
local retained_host=assert(retained_reader.weread)
retained_host:cacheMPArticles(book.book_id,{})
assert(retained_reader.status:onEndOfBook())
pump(function() return not retained_host._cached_chapter_open end)
local without_catalog=assert(retained_host._mp_article_list_view)
assert(#without_catalog.item_table==2 and without_catalog.item_table[1].text==b.title
    and without_catalog.item_table[2].text==retained.title,'empty catalog hid verified local articles')
local db=assert(retained_host.library_db:open())
local remove=assert(db:prepare('DELETE FROM saved_mp_articles WHERE cache_key=?'))
remove:bind(Identity.key(book,b)):step()
remove:close()
db:close()
without_catalog:onMenuSelect(without_catalog.item_table[1])
pump(function() return not retained_host._cached_chapter_open end)
assert(Reader.instance==retained_reader and retained_host._mp_article_list_view==without_catalog
    and UI:getTopmostVisibleWidget().text==tr('The saved article changed or is unavailable. Reopen its article list and try again.'),
    'removed download registration was accepted from a stale row')
UI:close(UI:getTopmostVisibleWidget())
assert(downloads_store.record(retained_host.library_db,owner,book,b,Identity.key(book,b)))
without_catalog:onMenuSelect(without_catalog.item_table[1])
pump(function() return Reader.instance and Reader.instance.document.file==path_b end)
selected=Reader.instance
assert(selected.document:getXPointer()==last_article_pointer and network[0]==0,
    'the catalog-free handoff lost the former article reading page')
selected.weread:cacheMPArticles(book.book_id,{a,legacy,conflict,conflict_two},{latest=true})
db=assert(selected.weread.library_db:open())
remove=assert(db:prepare('DELETE FROM saved_mp_articles WHERE cache_key=?'))
remove:bind(Identity.key(book,ambiguous)):step();remove:close()
remove=assert(db:prepare('DELETE FROM imported_mp_articles WHERE review_id=?'))
remove:bind(retained.reviewId):step();remove:close()
db:close()

local focus_catalog, focus_paths = {}, {}
local target_index=32
for index=1,34 do
    local article={reviewId='chooser-position-'..index,title=('分页定位文章 %02d'):format(index)}
    focus_catalog[index]=article
    if index==target_index then article.title=focus_catalog[3].title end
    if index==34 then article.title=focus_catalog[2].title end
    focus_paths[index]=save(book,article,'SYNTHETIC ARTICLE POSITION '..index)
end
local focus_target=focus_catalog[target_index]
local legacy_path=Content.mp_article_legacy_path(settings,book,focus_catalog[33])
local ambiguous_path=Content.mp_article_legacy_path(settings,book,focus_catalog[34])
for _,path in ipairs({legacy_path,ambiguous_path}) do
    write(path,'<html><body>'..string.rep('<p>SYNTHETIC LEGACY COPY</p>',160)..'</body></html>')
end
selected.weread:cacheMPArticles(book.book_id,focus_catalog)
selected:onClose(false)
print('PASS: reader and end-of-article picker include verified registry and exact imported links after directory refresh')

local function open_focus_reader(path)
    local instance=Reader:new{dimen=Device.screen:getSize(),document=require('document/documentregistry'):openDocument(path)}
    UI:show(instance)
    assert(instance.document:getPageCount()>4)
    while UI:getTopmostVisibleWidget()~=instance do UI:close(assert(UI:getTopmostVisibleWidget())) end
    instance.rolling:onGotoPage(4)
    return instance
end
local function assert_focus(chooser,index)
    assert(chooser.page==chooser:getPageNumber(index) and chooser.page>1,
        'the chooser did not open on the visible page of the current article')
    assert(chooser:getFocusItem().idx==index and chooser.item_table[index].mandatory==tr('Currently reading'),
        'the chooser did not focus and identify the exact open article')
end
local function choose_current(instance,chooser,index)
    local current_path,current_page=instance.document.file,instance:getCurrentPage()
    chooser:onMenuSelect(chooser.item_table[index])
    pump(function() return not instance.weread._cached_chapter_open end)
    assert(Reader.instance==instance and instance.document.file==current_path and instance:getCurrentPage()==current_page
        and not instance.weread._mp_article_list_view,'choosing the current article reopened or changed the reading page')
end

local focus_reader=open_focus_reader(focus_paths[target_index])
local chooser=open_reader_picker(focus_reader.weread)
assert_focus(chooser,target_index)
assert(chooser.item_table[3].text==focus_target.title and chooser.item_table[3].mandatory==tr('Cached'))
chooser:onLeftButtonTap()
chooser._shelf_popup.buttons[1][1].callback()
local query=chooser._shelf_popup
query:setInputText(focus_target.title)
query.buttons[1][3].callback()
assert(#chooser.item_table==2 and chooser.item_table[1].mandatory==tr('Cached')
    and chooser.item_table[2].mandatory==tr('Currently reading'),'title search lost the open article identity')
chooser:onLeftButtonTap()
chooser._shelf_popup.buttons[2][1].callback()
assert_focus(chooser,target_index)
choose_current(focus_reader,chooser,target_index)

-- Publishing a fresher version still leaves the exact open retained copy in focus.
local FocusVersions=require('weread.lib.mp_cache_versions')
local focus_key=assert(Identity.key(book,focus_target))
local focus_head=assert(FocusVersions.capture(book.cache_dir,focus_key))
local focus_nonce='0000000000000002'
local focus_name='article-'..focus_nonce..'.html'
write(focus_head.parent..'/'..focus_name,
    Content.render_mp_article_html(focus_target,'<p>SYNTHETIC NEW VERSION</p>',focus_key,focus_nonce))
assert(FocusVersions.publish(focus_head,focus_name))
chooser=open_reader_picker(focus_reader.weread)
assert_focus(chooser,target_index)
choose_current(focus_reader,chooser,target_index)
focus_reader:onClose(false)

focus_reader=open_focus_reader(legacy_path)
chooser=open_reader_picker(focus_reader.weread)
assert_focus(chooser,33)
choose_current(focus_reader,chooser,33)
local legacy_counterpart=focus_paths[33]
assert(os.rename(legacy_counterpart,legacy_counterpart..'.fixture-hidden'))
check_replaced_current_article(focus_reader,33)
assert(os.rename(legacy_counterpart..'.fixture-hidden',legacy_counterpart))
focus_reader:onClose(false)

focus_reader=open_focus_reader(ambiguous_path)
chooser=open_reader_picker(focus_reader.weread)
assert(chooser.page==1 and #chooser.item_table>=34,'an ambiguous old copy changed the default chooser position')
for _,item in ipairs(chooser.item_table) do
    assert(item.mandatory~=tr('Currently reading'),'an ambiguous legacy title was marked as the open article')
end
UI:close(chooser)
expect_adjacent_notice(focus_reader,1,'The saved article changed or is unavailable. Reopen its article list and try again.')
focus_reader.weread:cacheMPArticles(book.book_id,{a,legacy,conflict,conflict_two},{latest=true})
focus_reader:onClose(false)
assert(network[0]==0)
print('PASS: offline article picker focuses exact current, retained and unambiguous legacy copies across pages and title filters')

local FM=require('apps/filemanager/filemanager')
FM:showFiles(home)
local shelf=assert(FM.instance.weread)
local imported={book_id='MP_WXS_990084'}
imported.cache_dir=Content.book_resolved_dir(shelf.settings,imported.book_id,imported)
local imported_article={bookId=imported.book_id,reviewId=imported.book_id..'_saved',title='合成已导入文章 CAFÉ'}
local imported_path=save(imported,imported_article,'SYNTHETIC IMPORTED ARTICLE')
assert(require('weread.lib.mp_link_store').add(shelf.library_db,shelf.library_db:accountKey(),
    imported.book_id,imported_article.reviewId,imported_article.title))
assert(shelf.library_db:cacheShelf({{bookId=book.book_id,title=book.title},{bookId=unowned.book_id,title=unowned.title}},{}))
assert(shelf.library_db:cacheShelf({},{}))
assert(#assert(shelf.library_db:getShelf())==0)

local function select_group(index,groups,expected)
    groups:onGotoPage(groups:getPageNumber(index))
    groups:onMenuSelect(groups.item_table[index])
    pump(function() return not shelf._cached_chapter_open end)
    local list=assert(shelf._mp_article_list_view)
    assert(groups._shelf_popup==list and #list.item_table==expected and list.subtitle==tr('Only downloaded articles'))
    return list
end
local function switch_account(vid)
    shelf.settings:set('account',vid and {user_vid=vid,login_method='qr'} or {})
    shelf.settings:set('cookies',{})
    assert(shelf.settings:flush())
end
local function start_search(source,keyword,body)
    UI:forceRePaint()
    assert(source:onLeftButtonTap())
    local query_dialog=assert(source._shelf_popup)
    assert(query_dialog.title==tr('Find downloaded articles'))
    query_dialog:setInputText(keyword)
    local button=body and query_dialog.buttons[2][1] or query_dialog.buttons[1][2]
    if body then assert(button.text==tr('Search article text')) end
    button.callback()
end
local function article_search(groups,keyword,source,body)
    start_search(source or groups,keyword,body)
    pump(function() return not shelf._cached_chapter_open end)
    local results=assert(groups._shelf_popup)
    assert(results.title==tr('Search results'))
    return results.item_table,results
end
local function focus_result(result_menu,index)
    local FocusManager=require('ui/widget/focusmanager')
    for row,widgets in ipairs(result_menu.layout) do
        if widgets[1] and widgets[1].entry==result_menu.item_table[index] then
            assert(result_menu:moveFocusTo(1,row,FocusManager.FORCED_FOCUS))
            assert(result_menu:getFocusItem().idx==index)
            return result_menu.item_table[index]
        end
    end
    error('article search result is outside the visible focus layout')
end
local versions=require('weread.lib.mp_cache_versions')
local last_key=assert(Identity.key(book,b))
local earlier_head=assert(versions.capture(book.cache_dir,last_key))
local newer_name='article-0000000000000002.html'
local newer_path=earlier_head.parent..'/'..newer_name
write(newer_path,Content.render_mp_article_html(b,'<p>SYNTHETIC UPDATED ARTICLE</p>',last_key,'0000000000000002'))
assert(versions.publish(earlier_head,newer_name))
local groups=downloads(shelf)
assert(groups and #groups.item_table==3 and groups.item_table[1].text==tr('Continue the last downloaded article')
    and groups.item_table[1].mandatory==b.title,'the previously opened article is missing from downloads')
groups:onMenuSelect(groups.item_table[1])
pump(function() return Reader.instance and Reader.instance.document.file==path_b end)
local last_reader=Reader.instance
assert(last_reader.document:isXPointerInCurrentPage(last_article_pointer),'the saved article opened a different position')
last_reader.weread:cacheMPArticles(book.book_id,book.mp_articles)
last_reader:onClose(false)
FM:showFiles(home)
shelf=assert(FM.instance.weread)
assert(os.remove(earlier_head.selector.path))
assert(os.remove(newer_path))
local view
groups,view=downloads(shelf)
assert(groups and #groups.item_table==3,'only verified account associations should appear')
assert(os.rename(path_b,path_b..'.recent-missing'))
groups:onMenuSelect(groups.item_table[1])
pump(function() return not shelf._cached_chapter_open end)
assert(not Reader.instance and view._shelf_popup==groups
    and UI:getTopmostVisibleWidget().text==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(path_b..'.recent-missing',path_b))
assert(groups.title_bar_left_icon=='appbar.search','downloaded articles did not offer search')
local by_title={}
for index,item in ipairs(groups.item_table) do by_title[item.text]=index end
local own_index=assert(by_title[book.title])
local imported_index=assert(by_title[tr('Public Account')])
local scoped=open_group(shelf,groups,book.title)
local offset=scoped.item_table[1].text==tr('Continue the last downloaded article') and 1 or 0
assert(#scoped.item_table==3+offset)
local row=scoped.item_table[2+offset]
assert(os.rename(path_b,path_b..'.missing'))
scoped:onMenuSelect(row)
pump(function() return not shelf._cached_chapter_open end)
assert(shelf._mp_article_list_view==scoped and UI:getTopmostVisibleWidget().text
    ==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(path_b..'.missing',path_b))
UI:close(scoped)
assert(view._shelf_popup==groups and not groups._shelf_popup)
local focus=groups:getFocusItem()
local focused_index=focus and focus.idx
local matches,results=article_search(groups,'合成　文章')
assert(#matches==4,'cross-public-account search did not retain both same-title files or included an unavailable copy')
local seen={}
for _,item in ipairs(matches) do
    seen[item.mandatory]=(seen[item.mandatory] or 0)+1
end
assert(seen[book.title]==3 and seen[tr('Public Account')]==1)
matches,results=article_search(groups,'　'..tr('Public Account')..'　ＣＡＦＥ\204\129　',results)
assert(#matches==1 and matches[1].text==imported_article.title,'Unicode terms did not match across article and account names')
local import_row=matches[1]
assert(os.rename(imported_path,imported_path..'.gone'))
results:onMenuSelect(import_row)
pump(function() return not shelf._cached_chapter_open end)
assert(groups._shelf_popup==results and UI:getTopmostVisibleWidget().text
    ==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(imported_path..'.gone',imported_path))
UI:close(results)
focus=groups:getFocusItem()
assert(view._shelf_popup==groups and not groups._shelf_popup and (focus and focus.idx)==focused_index)

do
    local rows,body_results=article_search(groups,'SYNTHETIC IMPORTED ARTICLE',nil,true)
    assert(rows[2].text==imported_article.title and #rows==2,'offline body text did not find its registered HTML')
    assert(os.rename(imported_path,imported_path..'.body-search-missing'))
    body_results:onMenuSelect(rows[2])
    pump(function() return not shelf._cached_chapter_open end)
    assert(groups._shelf_popup==body_results and not Reader.instance and UI:getTopmostVisibleWidget().text
        ==tr('The saved article changed or is unavailable. Reopen its article list and try again.'))
    UI:close(UI:getTopmostVisibleWidget())
    assert(os.rename(imported_path..'.body-search-missing',imported_path))
    UI:close(body_results)
    rows,body_results=article_search(groups,'SYNTHETIC OTHER PUBLIC ACCOUNT',nil,true)
    assert(rows[2].text==tr('No matching articles in this batch.') and #rows==2,'body search exposed another account')
    UI:close(body_results)
end
local bulk={book_id='MP_WXS_990085',title='分页公众号'}
bulk.cache_dir=Content.book_resolved_dir(shelf.settings,bulk.book_id,bulk)
local registry=require('weread.lib.mp_saved_article_store')
local bulk_articles,bulk_candidates,bulk_catalog={},{},{}
for index=1,196 do
    local article={bookId=bulk.book_id,reviewId='batch-'..index}
    bulk_candidates[index]={article=article,key=assert(Identity.key(bulk,article))}
end
table.sort(bulk_candidates,function(left,right) return left.key<right.key end)
for index,entry in ipairs(bulk_candidates) do
    bulk_catalog[index]=entry.article
    if index<=135 then
        entry.article.title='未下载的文章 '..index
    else
        entry.article.title='原生结果批次 '..index
        bulk_articles[#bulk_articles+1]=entry
    end
end
bulk.mp_articles=bulk_catalog
bulk._library_account_key=shelf.library_db:accountKey()
local books=shelf.settings:get('books',{})
books[bulk.book_id]=bulk
shelf.settings:set('books',books)
assert(shelf.settings:flush())
for index,entry in ipairs(bulk_articles) do
    local article=entry.article
    local content=index==#bulk_articles and '正文独有<em>词汇</em> &amp; Needle' or 'SYNTHETIC BATCH ARTICLE'
    local path=save(bulk,article,content)
    entry.path=path
    if index==1 then
        local file=assert(io.open(path,'rb'))
        local raw=file:read('*a');file:close()
        write(path,(raw:gsub('</body>','')))
    end
    assert(registry.record(shelf.library_db,shelf.library_db:accountKey(),bulk,article,Identity.key(bulk,article)))
end
do
    local keyword='正文独有词汇 & NEEDLE'
    local rows,body_results=article_search(groups,keyword,nil,true)
    assert(rows[2].text==tr('No matching articles in this batch.'),'fixture did not exercise an empty first batch')
    local pages,skipped=0,0
    while true do
        pages=pages+1
        assert(pages<=8,'article body search did not exhaust its continuation')
        local summary=rows[pages==1 and 1 or 2].text
        local checked,missing_count=summary:match('(%d+)%D+(%d+)')
        assert(tonumber(checked)+tonumber(missing_count)<=12,'article body batch exceeded its bound')
        skipped=skipped+tonumber(missing_count)
        local more=rows[#rows]
        if more.text~=tr('Continue searching article text') then
            assert(rows[3].text==bulk_articles[#bulk_articles].article.title and #rows==3,
                'body search lost the match beyond the first batch')
            break
        end
        body_results:onGotoPage(body_results:getPageNumber(#rows))
        body_results:onMenuSelect(more)
        pump(function() return not shelf._cached_chapter_open end)
        body_results=assert(groups._shelf_popup)
        rows=body_results.item_table
    end
    assert(pages>=7 and skipped==1,'body search counted missing catalog results as skipped local copies')
    body_results:onFirstPage()
    focus_result(body_results,3)
    body_results:onMenuSelect(rows[1])
    pump(function() return not shelf._cached_chapter_open end)
    body_results=assert(groups._shelf_popup)
    assert(body_results.item_table[3].text==tr('No matching articles in this batch.'))
    body_results:onMenuSelect(body_results.item_table[#body_results.item_table])
    pump(function() return not shelf._cached_chapter_open end)
    body_results=assert(groups._shelf_popup)
    assert(body_results:getFocusItem().idx==3
        and body_results:getFocusItem().entry.text==bulk_articles[#bulk_articles].article.title,
        'revisiting a body-search batch lost its article focus')
    UI:close(body_results)
end
matches,results=article_search(groups,'分页 原生结果')
assert(#matches==61 and matches[61].text==tr('More results'))
local first_batch={}
for index=1,60 do first_batch[matches[index].text]=true end
do
    assert(results.page_num>1 and results.item_table[1].idx==1)
    results:onNextPage()
    results:onMenuSelect(matches[1])
    assert(not shelf._cached_chapter_open and not Reader.instance,'a hidden search row launched an article open')
    results:onMenuHold(matches[1])
    assert(not shelf._cached_chapter_open and not shelf._mp_export_picker,'a hidden search row launched an export check')
    results:onFirstPage()
    local first_focus=assert(results:getFocusItem()).idx
    local function cancel_after_turn(start)
        start()
        local job=assert(shelf._cached_chapter_open)
        local source_page=results.page
        results:onNextPage()
        results:onGotoPage(source_page)
        assert(not shelf._cached_chapter_open and not job.worker.job and groups._shelf_popup==results,
            'turning away and back revived a worker from an earlier page')
        assert(not Reader.instance and not shelf._mp_export_picker)
    end
    cancel_after_turn(function() results:onMenuSelect(matches[1]) end)
    cancel_after_turn(function() results:onMenuHold(matches[1]) end)
    cancel_after_turn(function() start_search(results,'已导入') end)
    assert(results:getFocusItem().idx==first_focus and #results.item_table==61,
        'cancelling a worker displaced the original results or changed focus')
    results:onMenuHold(matches[1])
    pump(function() return not shelf._cached_chapter_open end)
    local old_export=assert(shelf._mp_export_picker)
    results:onNextPage()
    results:onFirstPage()
    old_export.ok_callback()
    assert(not shelf.mp_export_job and not results._shelf_popup,'a confirmation from an earlier page began exporting')
    results:onGotoPage(results:getPageNumber(61))
    cancel_after_turn(function() results:onMenuSelect(matches[61]) end)
end
local saved_page=results.page
local first_visible=results:getFirstVisibleItemIndex()
local reading_index=math.min(first_visible+1,60)
assert(saved_page>1)
local reading_title=focus_result(results,reading_index).text
results:onMenuSelect(matches[61])
pump(function() return not shelf._cached_chapter_open end)
local later=assert(groups._shelf_popup)
assert(later~=results and #later.item_table==2 and later.item_table[1].text==tr('Previous results')
    and not first_batch[later.item_table[2].text],'the later search batch omitted a result or repeated an earlier one')
later:onMenuSelect(later.item_table[1])
pump(function() return not shelf._cached_chapter_open end)
results=assert(groups._shelf_popup)
assert(results~=later and #results.item_table==61)
assert(results.page==saved_page and results:getFocusItem().idx==reading_index
    and results:getFocusItem().entry.text==reading_title,'returning to the first batch lost its page or focus')
assert(results:onLeftButtonTap())
local dialog=assert(results._shelf_popup)
dialog:setInputText('cancelled refinement')
dialog.buttons[1][1].callback()
assert(groups._shelf_popup==results and results.page==saved_page
    and results:getFocusItem().entry.text==reading_title and not shelf._cached_chapter_open)
start_search(results,'　分页 原生结果　')
assert(groups._shelf_popup==results and results.page==saved_page
    and results:getFocusItem().entry.text==reading_title and not shelf._cached_chapter_open,
    'submitting the same title query reset the search position')

results:onMenuSelect(results.item_table[61])
pump(function() return not shelf._cached_chapter_open end)
later=assert(groups._shelf_popup)
local removed_path=bulk_articles[1].path
assert(os.rename(removed_path,removed_path..'.position-hidden'))
later:onMenuSelect(later.item_table[1])
pump(function() return not shelf._cached_chapter_open end)
results=assert(groups._shelf_popup)
assert(results~=later and #results.item_table==60
    and results:getFocusItem().idx==reading_index-1 and results:getFocusItem().entry.text==reading_title
    and not Reader.instance,'an index change restored the position of a different article')
assert(os.rename(removed_path..'.position-hidden',removed_path))
UI:close(results)
print('PASS: offline title and body search restore batch page and article focus, even after a result index shifts')

start_search(groups,'原生结果')
assert(shelf._cached_chapter_open)
require('weread.ui.cached_chapter_open').cancel(shelf,groups)
assert(not shelf._cached_chapter_open and not groups._shelf_popup,'cancelled search replaced the public-account list')
local imported_menu=select_group(imported_index,groups,1)
assert(imported_menu.item_table[1].text==imported_article.title)
assert(not shelf.settings:get_book(imported.book_id),'export fixture accidentally has a stored article catalog')
local function export_picker(source,item)
    assert(source:onMenuHold(item))
    pump(function() return not shelf._cached_chapter_open end)
    local picker=assert(shelf._mp_export_picker,'downloaded article hold did not offer export')
    assert(source._shelf_popup==picker and picker.ok_text==tr('Export EPUB')
        and picker.text:find(imported_article.title,1,true))
    return picker
end
local function confirm_export(picker)
    picker.ok_callback()
    local path=assert(shelf.mp_export_job).output.path
    pump(function() return not shelf.mp_export_job end)
    return path,shelf._mp_export_result
end
local imported_bytes=bytes(imported_path)
local picker=export_picker(imported_menu,imported_menu.item_table[1])
UI:close(picker)
picker.ok_callback()
assert(not shelf.mp_export_job and not imported_menu._shelf_popup,'closed picker started export')
picker=export_picker(imported_menu,imported_menu.item_table[1])
local previous_account=shelf.library_db.accountKey
shelf.library_db.accountKey=function() return 'another-export-account' end
picker.ok_callback()
shelf.library_db.accountKey=previous_account
assert(not shelf.mp_export_job and not imported_menu._shelf_popup,'other account confirmed export')
picker=export_picker(imported_menu,imported_menu.item_table[1])
assert(os.rename(imported_path,imported_path..'.original'))
write(imported_path,imported_bytes)
local failed_path,failed_export=confirm_export(picker)
local lfs=require('libs/libkoreader-lfs')
assert(not failed_export and not lfs.symlinkattributes(failed_path),'replacement source was exported')
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(imported_path..'.original',imported_path))
UI:close(imported_menu)
local stale_import=imported_menu.item_table[1]
imported_menu:onMenuHold(stale_import)
assert(not shelf._cached_chapter_open and not shelf._mp_export_picker,'closed article list began export')
imported_menu=select_group(imported_index,groups,1)
local html_export,result=confirm_export(export_picker(imported_menu,imported_menu.item_table[1]))
assert(result and bytes(imported_path)==imported_bytes and shelf._mp_article_list_view==imported_menu)
local generated=require('weread.lib.source_archive').read(html_export,{['EPUB/article.xhtml']=1024*1024})
assert(generated and generated['EPUB/article.xhtml']:find('SYNTHETIC IMPORTED ARTICLE',1,true))
UI:close(result)
UI:close(imported_menu)

-- An EPUB version with the exact same registered identity is copied byte-for-byte.
local imported_key=assert(Identity.key(imported,imported_article))
local head=assert(versions.capture(imported.cache_dir,imported_key))
local epub_nonce='0000000000000003'
local epub_name='article-'..epub_nonce..'.epub'
local epub_path=head.parent..'/'..epub_name
local epub_info=lfs.symlinkattributes(html_export)
local Epub=require('weread.lib.mp_epub_records')
local proof=Epub.inspect(html_export,epub_info,imported_key)
local staging=assert(require('weread.lib.notes_export_file').create(head.parent,'fixture','epub'))
local written=Epub.write({path=html_export,info=epub_info,key=imported_key},staging,epub_nonce,proof.source_sha256)
assert(written.ok and staging:accept(written.bytes) and os.rename(staging.path,epub_path) and versions.publish(head,epub_name))
do
    local rows,body_results=article_search(groups,'SYNTHETIC IMPORTED ARTICLE',nil,true)
    assert(rows[2].text==imported_article.title,'body search did not read the generated EPUB article spine')
    UI:close(body_results)
end
matches,results=article_search(groups,'已导入')
assert(#matches==1 and matches[1].text==imported_article.title)
local copied,copy_result=confirm_export(export_picker(results,matches[1]))
assert(copy_result and bytes(copied)==bytes(epub_path),'EPUB export did not copy the exact saved version')
UI:close(copy_result)
UI:close(results)
assert(os.remove(head.selector.path) and os.remove(copied) and os.remove(html_export))
assert(network[0]==0 and bytes(imported_path)==imported_bytes)
print('PASS: downloaded articles hold exports exact catalog-free HTML or EPUB; stale picker, account and replacement refused; no requests')
local stale_group=groups.item_table[own_index]
matches,results=article_search(groups,'已导入')
local stale_result=matches[1]
start_search(results,'同名')
switch_account('900007')
stale_group.callback()
pump(function() return not shelf._cached_chapter_open end)
assert(groups._shelf_popup==results,'a result was published after the account changed')
stale_result.callback()
assert(not shelf._cached_chapter_open and not Reader.instance)
local registered=require('weread.lib.mp_saved_article_store')
local active_account=shelf.library_db:accountKey()
assert(not registered.record(shelf.library_db,active_account,other,a,Identity.key(unowned,a)))
assert(registered.record(shelf.library_db,active_account,other,a,Identity.key(other,a)))
assert(shelf.library_db:cacheShelf({{bookId=book.book_id,title=book.title},{bookId=other.book_id,title=other.title}},{}))
groups=downloads(shelf)
local labels={}
for _,item in ipairs(groups and groups.item_table or {}) do labels[#labels+1]=item.text end
assert(groups and #groups.item_table==1 and groups.item_table[1].text==other.title,
    'account switch did not isolate the downloaded groups: '..table.concat(labels,', '))
switch_account(nil)
groups=downloads(shelf)
assert(not groups and UI:getTopmostVisibleWidget().text==tr('No public accounts have downloaded articles.'))
UI:close(UI:getTopmostVisibleWidget())
switch_account('900000')
groups=downloads(shelf)
matches,results=article_search(groups,'已导入')
assert(#matches==1 and matches[1].text==imported_article.title)
results:onMenuSelect(matches[1])
pump(function() return Reader.instance and Reader.instance.document.file==imported_path end)
assert(network[0]==0)
Reader.instance:onClose(false)
do
    local original_size=G_reader_settings:readSetting('items_per_page')
    G_reader_settings:saveSetting('items_per_page',2)
    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    groups=assert(downloads(shelf))
    local bulk_row,bulk_index
    for index,item in ipairs(groups.item_table) do
        if item.text==bulk.title then bulk_row,bulk_index=item,index;break end
    end
    assert(bulk_row and groups.page_num>1)
    local group_page=groups:getPageNumber(bulk_index)
    groups:onGotoPage(group_page)
    groups:onNextPage()
    groups:onMenuSelect(bulk_row)
    assert(not shelf._cached_chapter_open and not groups._shelf_popup,'a hidden public account began checking its articles')
    groups:onGotoPage(group_page)
    groups:onMenuSelect(bulk_row)
    assert(shelf._cached_chapter_open)
    groups:onNextPage()
    groups:onGotoPage(group_page)
    assert(not shelf._cached_chapter_open and not groups._shelf_popup,'a retired public-account scan continued')
    local catalog=select_group(bulk_index,groups,61)
    local entry=catalog.item_table[1]
    assert(catalog.page_num>1 and entry.idx==1)
    catalog:onNextPage()
    catalog:onMenuSelect(entry)
    catalog:onMenuHold(entry)
    assert(not shelf._cached_chapter_open and not shelf._mp_export_picker,'a hidden catalog row began reading or exporting')
    catalog:onFirstPage()
    catalog:onMenuSelect(entry)
    assert(shelf._cached_chapter_open)
    catalog:onNextPage()
    catalog:onFirstPage()
    assert(not shelf._cached_chapter_open and not Reader.instance and groups._shelf_popup==catalog,
        'the departed catalog page displaced the list')
    UI:close(catalog)
    UI:close(groups)
    if original_size then G_reader_settings:saveSetting('items_per_page',original_size)
    else G_reader_settings:delSetting('items_per_page') end
end
do
    local epub_head=assert(versions.capture(imported.cache_dir,imported_key))
    assert(versions.publish(epub_head,epub_name))
    local epub_reader=open_focus_reader(epub_path)
    check_replaced_current_article(epub_reader,1)
    epub_reader:onClose(false)
    assert(os.remove(epub_head.selector.path) and os.remove(epub_path))
end

FM:showFiles(home)
shelf=assert(FM.instance.weread)
groups=assert(downloads(shelf))
local own_group=open_group(shelf,groups,book.title)
local resume_offset=own_group.item_table[1].text==tr('Continue the last downloaded article') and 1 or 0
local article_row=own_group.item_table[2+resume_offset]
own_group:onGotoPage(own_group:getPageNumber(article_row.idx))
own_group:onMenuSelect(article_row)
pump(function() return Reader.instance and Reader.instance.document.file==path_b end)
remember_location('first',Reader.instance,4)
Reader.instance:onClose(false)
local resumed_head=assert(versions.capture(book.cache_dir,last_key))
write(newer_path,Content.render_mp_article_html(b,'<p>SYNTHETIC UPDATED ARTICLE KEPT SEPARATE</p>',last_key,'0000000000000002'))
assert(versions.publish(resumed_head,newer_name))

FM:showFiles(home)
shelf=assert(FM.instance.weread)
local remaining_head=assert(versions.capture(imported.cache_dir,imported_key))
local remaining_nonce='0000000000000004'
local remaining_name='article-'..remaining_nonce..'.html'
local remaining_path=remaining_head.parent..'/'..remaining_name
write(remaining_path,Content.render_mp_article_html(imported_article,
    string.rep('<p>SYNTHETIC IMPORTED ARTICLE REMAINING VERSION</p>',100),imported_key,remaining_nonce))
assert(versions.publish(remaining_head,remaining_name))
groups=assert(downloads(shelf))
local import_group=open_group(shelf,groups,tr('Public Account'))
import_group:onMenuSelect(import_group.item_table[#import_group.item_table])
pump(function() return Reader.instance and Reader.instance.document.file==remaining_path end)
remember_location('imported',Reader.instance,3)
Reader.instance:onClose(false)
assert(os.remove(remaining_head.selector.path) and os.remove(imported_path))
do
    FM:showFiles(home)
    shelf=assert(FM.instance.weread)
    local recovery={book_id=recovery_id,title='合成损坏缓存公众号',mp_articles={recovery_article}}
    recovery.cache_dir=Content.book_resolved_dir(shelf.settings,recovery_id,recovery)
    local records=shelf.settings:get('books',{});records[recovery_id]=recovery
    shelf.settings:set('books',records);shelf.settings:flush()
    local key=assert(Identity.key(recovery,recovery_article))
    local parent=assert(Identity.prepare(recovery.cache_dir,key)):match('^(.*)/[^/]+$')
    local old_path=parent..'/'..recovery_old
    local old_body=string.rep('<p>SYNTHETIC PREVIOUS ARTICLE ORIGINAL PAGE</p>',140)
    write(old_path,Content.render_mp_article_html(recovery_article,old_body,key,'0000000000000006'))
    write(parent..'/'..recovery_new,Content.render_mp_article_html(recovery_article,'<p>SYNTHETIC NEW ARTICLE</p>',key,'0000000000000007'))
    write(parent..'/article-0000000000000008.html',Content.render_mp_article_html(recovery_article,'<p>OTHER ACCOUNT</p>',
        string.rep('a',64),'0000000000000008'))
    assert(lfs.touch(old_path,1700000000,1700000000))
    local ExportFile=require('weread.lib.notes_export_file')
    local plain=assert(ExportFile.create(parent,'article-source','epub'))
    local archived=require('weread.lib.mp_export').write({path=old_path,identity=lfs.symlinkattributes(old_path),
        book=recovery,article=recovery_article},plain,{})
    assert(archived.ok and plain:accept(archived.bytes))
    local source_info=lfs.symlinkattributes(plain.path)
    local plan=Epub.inspect(plain.path,source_info,key)
    local temporary=assert(ExportFile.create(parent,'article-stamped','epub'))
    local stamped=Epub.write({path=plain.path,info=source_info,key=key},temporary,recovery_epub_nonce,plan.source_sha256)
    local saved_epub=parent..'/article-'..recovery_epub_nonce..'.epub'
    assert(stamped.ok and temporary:accept(stamped.bytes) and os.rename(temporary.path,saved_epub))
    assert(os.remove(plain.path) and lfs.touch(saved_epub,1800000000,1800000000))
    assert(registered.record(shelf.library_db,shelf.library_db:accountKey(),recovery,recovery_article,key))
    assert(versions.publish(assert(versions.capture(recovery.cache_dir,key)),recovery_new))
    shelf:openFile(old_path)
    pump(function() return Reader.instance and Reader.instance.document.file==old_path end)
    remember_location('damaged-article',Reader.instance,3)
    Reader.instance:onClose(false)
    FM:showFiles(home)
    assert(FM.instance.weread):openFile(saved_epub)
    pump(function() return Reader.instance and Reader.instance.document.file==saved_epub end)
    remember_location('damaged-article-epub',Reader.instance,4)
    Reader.instance:onClose(false)
    write(parent..'/current','truncated selector')
end
assert(network[0]==0)
print('PASS: the offline reader kept its exact page after same-path HTML, legacy HTML and EPUB replacements')
print('PASS: page navigation cancels stale searches, account scans, article opens and export intent; offline workers made zero requests')
print('PASS: last downloaded article resumes the exact saved version and page')
print('PASS: native Downloaded books settings -> offline accounts and articles; cross-account-list search, pagination, cancellation and ownership')
os.exit(0)
