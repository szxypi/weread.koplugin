package.path='./?.lua;'..package.path
local Transfer=require('weread.lib.shelf_snapshot_transfer')

-- Tokenize fixture objects to exercise record boundaries without a native JSON
-- module. The packaged KOReader smoke test uses the production JSON codec.
local objects, codec={}, {}
function codec:json_encode(value)
    local token=tostring(#objects+1)..(type(value)=='table' and value.padding or '')
    objects[#objects+1]={token=token,value=value}
    return token
end
function codec:json_decode(token)
    local entry=objects[tonumber(token:match('^%d+'))]
    assert(entry and entry.token==token,'invalid fixture token')
    return entry.value
end

local input={account='fixture', books={{bookId='9007199254740993'}, {bookId='CB_Saved'}},
    archives={false,{archiveId='2',bookIds={'9007199254740993'}}}, recent={},
    recent_limit=24, preferences={account='fixture',values={home_browse_v1={anchor=2}}}}
local function encode(snapshot)
    local blocks={}
    assert(Transfer.write(codec,snapshot,function(bytes) blocks[#blocks+1]=bytes;return true end))
    return table.concat(blocks)
end
local wire=encode(input)
for width=1,#wire do
    local receive,finish=Transfer.reader(codec,'fixture')
    for offset=1,#wire,width do assert(receive(wire:sub(offset,offset+width-1))) end
    local result=assert(finish(true))
    assert(#result.books==2 and result.books[1].bookId=='9007199254740993'
        and result.books[2].bookId=='CB_Saved')
    assert(#result.archives==2 and result.archives[1]==false and result.recent_limit==24
        and result.preferences.values.home_browse_v1.anchor==2 and #result.recent==0 and not finish(false))
end

local value={account='fixture', books={{bookId='42',padding=('x'):rep(200000)}}}
wire=encode(value)
local receive,finish=Transfer.reader(codec,'fixture')
for offset=1,#wire,7777 do assert(receive(wire:sub(offset,offset+7776))) end
assert(finish(true).books[1].padding==value.books[1].padding)
assert(finish(true).archives==nil and finish(true).recent==nil)
receive,finish=Transfer.reader(codec,'fixture')
assert(receive(encode({account='fixture',books={},archives={}})))
assert(#finish(true).books==0 and #finish(true).archives==0)
receive,finish=Transfer.reader(codec,'different')
assert(not receive(wire) and not finish(true),'snapshot crossed accounts')

local partial='h'..codec:json_encode({account='fixture',counts={b=2}})..'\n'
local book='b'..codec:json_encode({bookId='75'})..'\n'
for _,raw in ipairs({'end\n',partial,partial..book,partial..book..'end\n',
    partial..book:sub(1,-2),partial..book..book..book..'end\n',
    partial..book..book..'end\nextra'}) do
    receive,finish=Transfer.reader(codec,'fixture')
    assert(not receive(raw) or not finish(true),'invalid snapshot was applied')
end
print('PASS: shelf snapshot framing, exact IDs, account and missing versus empty lists')
