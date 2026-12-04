package.path='./?.lua;'..package.path
package.preload['ui/uimanager']=function() return {} end
package.preload['ui/widget/buttondialog']=function() return {} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
local selected, token, write_error, read_error, removes
local Store = {}
function Store.account(host) return host.library_db:accountKey() end
function Store.find_book() return selected,read_error end
function Store.remove(_,row)
    removes=removes+1
    if selected~=row then return nil,'stale' end
    if write_error then return nil,write_error end
    selected=nil
    return true
end
function Store.add_book(_,account,book)
    if write_error then return nil,write_error end
    token=token+1
    selected={account=account, book_id=book.bookId, token=token}
    return selected
end
package.loaded['weread.lib.read_later']=Store
local Quick=require('weread.ui.book_quick_actions')
local account,active
local db={getProfileState=function() end,accountKey=function() return account end}
local host={settings={data_dir='/tmp/test-read-later'},library_db=db,showInfo=function(self,text) self.info=text end}
local book={bookId='42', title='Fixture'}
local function current() return active end
local function reset()
    account,active='one',true
    host.settings.data_dir='/tmp/test-read-later'
    selected,write_error,read_error=nil,nil,nil
    token,removes=0,0
    host.info,host._weread_suspended=nil,nil
    book._library_account_key,book._official_profile,book.bookId=nil,nil,'42'
end
reset()
local displayed
local item=assert(Quick.read_later_action(host,book,current,function(row) displayed=row end))
local add=item.callback
add()
assert(displayed==item and item.text=='Remove from Read later' and selected.token==1)
add()
assert(token==1 and removes==0)
local remove=item.callback
remove()
assert(item.text=='Add to Read later' and not selected)
remove()
assert(removes==1)
for _,event in ipairs({'account','page','suspend','id','directory','ownership'}) do
    reset()
    item=assert(Quick.read_later_action(host,book,current))
    if event=='account' then account='two'
    elseif event=='page' then active=false
    elseif event=='suspend' then host._weread_suspended=true
    elseif event=='id' then book.bookId='43'
    elseif event=='directory' then host.settings.data_dir='/other-profile'
    else book._library_account_key='two' end
    item.callback()
    assert(not selected and not host.info)
end
reset()
for _,reason in ipairs({'full','storage','unavailable'}) do
    write_error=reason
    assert(Quick.read_later_action(host,book,current)).callback()
    assert(not selected and host.info:find(reason=='full' and 'full' or 'storage'))
end
reset()
read_error='storage'
assert(Quick.read_later_action(host,book,current)).callback()
assert(not selected and host.info:find('storage'))
reset()
selected={token=1}
item=assert(Quick.read_later_action(host,book,current))
selected={token=2}
item.callback()
assert(selected.token==2 and host.info:find('changed'))
book._official_profile='other'
assert(not Quick.read_later_action(host,book,current))
print('Read later book actions preserve account, document and membership identity')
