package.path='./?.lua;./?/init.lua;'..package.path
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local public_reads,personal_reads,public_writes,personal_writes=0,0,0,0
local account,change,personal_source=nil,false,'native'
local personal_books,public_books={},{}
local function visit_books(books,visit)
    for _,book in ipairs(books) do if visit(book)==false then break end end
    return true
end
local personal_generation='personal-generation'
local personal_missing,public_generation,public_remembered,personal_remembered=false,'public-generation',0,0
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.discovery_cache']=function() return {new=function() return {
    read=function(_self,query,cursor)
        personal_reads=personal_reads+1
        if not personal_missing then return {kind=query and query.kind or 'search',source_kind=personal_source,cursor=cursor,
            _cache_view={key=query and (query.category_id or query.keyword),generation=personal_generation}} end
    end,
    visit_saved_books=function(_self,visit) return visit_books(personal_books,visit) end,
    write=function() personal_writes=personal_writes+1;return 'personal-generation' end,
    remember=function(_self,state,_position,shared_public)
        assert(state._shared_public_category==shared_public)
        personal_remembered=personal_remembered+1;return true
    end,
} end} end
package.preload['weread.lib.public_discovery_cache']=function() return {new=function() return {
    read=function(_self,query,cursor)
        public_reads=public_reads+1
        if change then account='signed-in' end
        if query and query.kind~='category' then return nil end
        return {kind='category',source_kind='public',cached=true,cursor=cursor,
            _cache_view={key=query and query.category_id,generation=public_generation}}
    end,
    visit_saved_books=function(_self,visit)
        if change then account='signed-in' end
        return visit_books(public_books,visit)
    end,
    remember=function() public_remembered=public_remembered+1;return true end,
    write=function(_self,state)
        public_writes=public_writes+1
        if state.kind=='category' and state.source_kind=='public' then return 'public-generation' end
    end,
} end} end
local UI=require('weread.ui.discovery_cache')
local host={settings={},client={},library_db={accountKey=function() return account end},showTransientInfo=function() end}
local query={kind='category',category_id='100000',category_title='Category',rank=false}
local value=UI.read(host,query,0)
expect(value and value.kind=='category' and value.account==nil and public_reads==1 and personal_reads==0,
    'anonymous category batches cannot be reopened offline')
expect(UI.read(host,{kind='search',keyword='private'})==nil and personal_reads==0,'guest opened personal cache')
expect(UI.read(host).kind=='category','guest last category was not restored')
local state={kind='category',source_kind='public'}
expect(UI.save(host,state) and state._cache_generation=='public-generation' and public_writes==1,'guest public batch not saved')
expect(not UI.save(host,{kind='search',source_kind='native'}) and personal_writes==0,'guest saved personal query')
local before_public_writes=public_writes
expect(not UI.save(host,{kind='search',source_kind='public'}) and public_writes==before_public_writes,
    'guest public search persisted a query in the shared cache')
account='signed-in';local before=public_reads
expect(UI.read(host,query).account=='signed-in' and personal_reads==1 and public_reads==before,'signed-in cache routing changed')
expect(UI.read(host,{kind='search',keyword='test',public_only=true})==nil,'public search loaded a native cache')
personal_source='public'
expect(UI.read(host,{kind='search',keyword='test',public_only=true}).source_kind=='public',
    'public search could not reopen its own account-scoped cache')
state={kind='category',source_kind='public',account=account}
expect(UI.save(host,state) and personal_writes==1,'signed-in category lost account-local cache')
personal_missing=true;before=public_reads
expect(not UI.read(host) and not UI.read(host,{kind='recommend'}) and not UI.read(host,query,20) and public_reads==before,
    'signed-in account used the last guest page or fetched a public batch without an explicit first page')
value=UI.read(host,query,0)
expect(value and value._shared_public_category and value.account==account and public_reads==before+1,
    'missing account category did not open the explicit guest batch')
expect(UI.remember(host,value,{anchor=1}) and public_remembered==0 and personal_remembered==1,
    'borrowed category position was not confined to the signed-in account')
personal_missing=false;local personal_before=personal_reads
local next_batch=UI.read(host,query,20,value)
expect(next_batch and next_batch.cursor==20 and next_batch._shared_public_category and personal_reads==personal_before,
    'public continuation mixed in a new account cache')
public_generation='replaced'
expect(not UI.read(host,query,20,value),'continuation silently switched to a replaced public chain')
local owned=assert(UI.read(host,query,0))
local own_batch=UI.read(host,query,20,owned)
expect(own_batch and not own_batch._shared_public_category,'account continuation unexpectedly switched to public cache')
personal_generation='personal-replaced'
expect(not UI.read(host,query,20,owned),'account continuation silently switched to a replaced chain')
personal_generation=owned._cache_view.generation;personal_source='gateway'
expect(not UI.read(host,query,20,owned),'account continuation mixed sources')
personal_source=owned.source_kind
local mismatched_query={kind='category',category_id='200000',category_title='Other category',rank=false}
expect(not UI.read(host,mismatched_query,20,owned),'account continuation mixed different queries')
expect(not UI.read(host,query,20,{account=account,source_kind=personal_source,cached=true}),
    'account continuation accepted a missing cache reference')
personal_missing=true
expect(not UI.read(host,query,20,owned),'missing account continuation spilled into public cache')
change=true;account='another-account'
expect(not UI.read(host,query,0),'guest backstop read crossed a login boundary')
account=nil;change=true
expect(UI.read(host,query)==nil,'guest read crossed login boundary')

local function result_book(id,title)
    return {bookId=id,title=title,author='Author'}
end
change=false;account='signed-in'
for index=1,UI.SAVED_BOOK_LIMIT do
    personal_books[index]=result_book(tostring(index),'Saved match')
end
public_books={result_book('1','Saved public duplicate')}
local results=UI.search_books(host,'saved author')
expect(results and #results.books==UI.SAVED_BOOK_LIMIT and not results.next_cursor
    and results.books[1].title=='Saved match','a duplicate caused truncation or displaced the account result')
public_books[2]=result_book('public','Saved public result')
public_books[3]=result_book('other','Different title')
public_books[4]=result_book('MP_WXS_20','Not a bookstore book')
local browse=UI.search_books(host,'')
expect(#browse.books==UI.SAVED_BOOK_LIMIT and browse.next_cursor and browse.books[1].title=='Saved match',
    'unfiltered browsing lost account priority or its continuation')
local remaining=UI.search_books(host,'',browse.next_cursor)
expect(#remaining.books==2 and remaining.books[2].bookId=='other' and not remaining.next_cursor,
    'unfiltered browsing skipped a public book or included the account container')
expect(UI.search_books(host,'saved',browse.next_cursor).changed,'a browse cursor was reused for a filtered search')
public_books[3],public_books[4]=nil,nil
results=UI.search_books(host,'saved')
expect(results and #results.books==UI.SAVED_BOOK_LIMIT and results.next_cursor,'first batch hid additional matches')
local cursor=results.next_cursor
local next_page=UI.search_books(host,'saved',cursor)
expect(next_page and #next_page.books==1 and next_page.books[1].bookId=='public' and not next_page.next_cursor,
    'continuation lost a shared result or returned a duplicate')
local original=table.remove(personal_books,2)
local changed=UI.search_books(host,'saved',cursor)
expect(changed and changed.changed and #changed.books==0,'an old cursor skipped a result after the cache changed')
table.insert(personal_books,2,original)
account=nil
results=UI.search_books(host,'saved')
expect(results and #results.books==2 and not results.account and not results.next_cursor,'guest searched the account cache')
change=true
expect(UI.search_books(host,'saved')==nil,'cache lookup accepted a result across a login change')
print('discovery_guest_cache_spec: '..checks..' checks')
