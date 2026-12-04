-- Real account-scoped SQLite, native menus and offline sort; synthetic only.
return function(plugin,mode,pump,evidence)
    local UI=require('ui/uimanager')
    local original_db,original_indexes=plugin.library_db,plugin.settings.get_book_indexes
    local original_filters=plugin.shelf_filters
    local original_shelf=plugin.settings:get('shelf')
    local original_sort,original_view,original_paged=original_shelf.sort_order,original_shelf.view_mode,original_shelf.paginated
    local vid='sort-account-a'
    local local_settings={data_dir=evidence,get=function(_,key,default)
        if key=='account' then return {user_vid=vid} end
        return default
    end}
    local db=require('weread.lib.library_db'):new(local_settings)
    plugin.library_db=db
    local owner=db:accountKey()
    local books={}
    for i=1,26 do books[i]={bookId=tostring(901000+i),title='合成进度书 '..i,isTop=i==7 and 1 or 0} end
    local archives={{archiveId=2,name='合成分组',bookIds={'901001','901003','901004','901006','901008','901009','901010'}}}
    local snapshots={{book_id='901001',percent=0,exact_percent=0,fetched_at=1000},{book_id='901002',percent=85,fetched_at=1000},
        {book_id='901003',percent=50,fetched_at=1000},{book_id='901004',percent=50,fetched_at=1000},
        {book_id='901005',percent=100,fetched_at=1000},{book_id='901007',percent=60,fetched_at=1000},
        {book_id='901008',percent=0,exact_percent=0,fetched_at=1000},
        {book_id='901009',percent=0,exact_percent=0.25,fetched_at=1000},
        {book_id='901010',percent=0,exact_percent=0.1,fetched_at=1000},
        {book_id='901011',percent=0,fetched_at=1000}, -- rounded legacy zero
        {book_id='901012',percent=50,exact_percent=50.6,fetched_at=1000}}
    if mode=='live' then
        assert(db:putShelfProgress(snapshots))
        vid='sort-account-b';assert(db:putShelfProgress({{book_id='901002',percent=7,fetched_at=1000}}));vid='sort-account-a'
    end
    local dir=evidence..'/progress-sort-book'
    local fractional_dir=evidence..'/progress-sort-fractional-book'
    if mode=='live' then
        assert(require('weread.lib.book_store').save(plugin.settings,'901001',{book_id='901001',cache_dir=dir,
            pending_upload_account=owner,pending_upload_position={book_id='901001',percent=90}}))
        assert(require('weread.lib.book_store').save(plugin.settings,'901010',{book_id='901010',cache_dir=fractional_dir,
            pending_upload_account=owner,pending_upload_position={book_id='901010',percent=0.8}}))
    end
    plugin.settings.get_book_indexes=function() return {['901001']={cache_dir=dir},['901010']={cache_dir=fractional_dir}} end
    plugin.shelf_filters={};plugin.shelf_group_key=nil;plugin.shelf_multi_groups={}
    local shelf=plugin.settings:get('shelf');shelf.view_mode='cover';shelf.paginated=true;shelf.sort_order='default'
    plugin.settings:set('shelf',shelf);plugin:applyShelfSnapshot(books,archives);plugin:showShelfView('books')
    local function select_sort(button)
        local old=assert(plugin.shelf_view);old.on_sort();local dialog=assert(old._shelf_popup)
        if button==8 and mode=='live' then
            UI:forceRePaint();require('device').screen:shot(evidence..'/progress-sort-menu.png')
        end
        assert(dialog.buttons[button] and dialog.buttons[button][1]);dialog.buttons[button][1].callback()
        pump(function() return plugin.shelf_view and plugin.shelf_view~=old end)
        return plugin.shelf_view
    end
    local view=select_sort(8)
    local expected={'901007','901005','901001','901002','901012','901003','901004','901010','901009','901008','901006','901011'}
    for i,id in ipairs(expected) do assert(view.books[i].bookId==id,'descending order lost exact progress, stable ties or unknown placement') end
    assert(view.books[3]._shelf_progress==90 and view.books[3]._shelf_progress_local,'local pending progress lost priority')
    assert(view.books[8]._shelf_progress_exact==0.8 and view.books[8]._shelf_progress_local,
        'fractional local progress did not override the cached cloud value')
    assert(view.page_count>1);UI:forceRePaint()
    if mode=='live' then require('device').screen:shot(evidence..'/progress-sort-result.png') end
    local order=view.books
    assert(db:putShelfProgress({{book_id='901002',percent=5,fetched_at=1001}}))
    view.on_page_changed(2);view=plugin.shelf_view
    assert(view.books==order and view.books[4].bookId=='901002','page change unexpectedly reordered live results')
    plugin:showShelfView('books');view=plugin.shelf_view
    assert(view.books[4].bookId=='901012','fresh view did not use latest cached progress')
    assert(db:putShelfProgress({{book_id='901002',percent=85,fetched_at=1000}}))
    view=select_sort(9)
    local ascending={'901007','901008','901009','901010','901003','901004','901012','901002','901001','901005','901006','901011'}
    for i,id in ipairs(ascending) do assert(view.books[i].bookId==id,'ascending order lost exact progress, stable ties or unknown placement') end
    local old=view;old.on_select_group('archive:2');pump(function() return plugin.shelf_view~=old end)
    view=plugin.shelf_view
    local group_order={'901008','901009','901010','901003','901004','901001','901006'}
    assert(#view.books==#group_order)
    for i,id in ipairs(group_order) do assert(view.books[i].bookId==id,'group lost exact progress sort') end
    plugin:showShelfView('books','合成进度书 3')
    assert(#plugin.shelf_view.books==1 and plugin.shelf_view.books[1].bookId=='901003','progress sort broke group search')
    vid='sort-account-b';plugin.shelf_group_key=nil;plugin.shelf_multi_groups={};plugin:showShelfView('books')
    view=plugin.shelf_view
    assert(view.books[1].bookId=='901007' and view.books[2].bookId=='901002' and view.books[2]._shelf_progress==7,
        'another account inherited cached or pending progress')
    UI:forceRePaint();plugin:closeWeReadUI()
    plugin.settings.get_book_indexes=original_indexes;plugin.library_db=original_db;plugin.shelf_filters=original_filters
    shelf=plugin.settings:get('shelf');shelf.sort_order=original_sort;shelf.view_mode=original_view;shelf.paginated=original_paged
    plugin.settings:set('shelf',shelf);plugin.settings:flush()
    plugin.shelf_group_key=nil;plugin.shelf_multi_groups={}
    return true
end
