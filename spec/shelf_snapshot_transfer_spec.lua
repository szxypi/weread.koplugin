package.path='./?.lua;'..package.path
local Transfer=require('weread.lib.shelf_snapshot_transfer')

-- Tokenize fixture objects to exercise record boundaries without a native JSON
-- module. The packaged KOReader smoke test uses the production JSON codec.
local objects, codec={}, {}
local array_mt={}
function codec:json_encode(value)
    local token=tostring(#objects+1)..(type(value)=='table' and value.padding or '')
    objects[#objects+1]={token=token,value=value}
    return token
end
function codec:json_decode(token)
    if token=='[]' then return setmetatable({},array_mt) end
    local entry=objects[tonumber(token:match('^%d+'))]
    assert(entry and entry.token==token,'invalid fixture token')
    return entry.value
end

local input={account='fixture', books={{bookId='9007199254740993'}, {bookId='CB_Saved'}},
    archives={false,{archiveId='2',bookIds={'9007199254740993'}}}, recent={},
    recent_limit=24, preferences={account='fixture',values={home_browse_v1={anchor=2}}}}
local function encode(snapshot, compression, native_decode, kind)
    local blocks={}
    assert(Transfer.write(codec,snapshot,function(bytes) blocks[#blocks+1]=bytes;return true end,compression,native_decode,kind))
    return table.concat(blocks)
end
local function drain(result)
    while type(result)=='function' do result=result() end
    return result
end
local wire=encode(input)
for width=1,#wire do
    local receive,finish=Transfer.reader(codec,'fixture')
    for offset=1,#wire,width do assert(drain(receive(wire:sub(offset,offset+width-1)))) end
    local result=assert(finish(true))
    assert(#result.books==2 and result.books[1].bookId=='9007199254740993'
        and result.books[2].bookId=='CB_Saved')
    assert(#result.archives==2 and result.archives[1]==false and result.recent_limit==24
        and result.preferences.values.home_browse_v1.anchor==2 and #result.recent==0 and not finish(false))
end

local value={account='fixture', books={{bookId='42',padding=('x'):rep(200000)}}}
wire=encode(value)
local receive,finish=Transfer.reader(codec,'fixture')
for offset=1,#wire,7777 do assert(drain(receive(wire:sub(offset,offset+7776)))) end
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
    assert(not drain(receive('r\n'..raw)) or not finish(true),'invalid snapshot was applied')
end

local blocks={}
local compression={
    encode=function(raw)
        local token=tostring(#blocks+1)
        blocks[#blocks+1]=raw
        return token
    end,
    decode=function(token) return blocks[tonumber(token)] end,
}
local compressible={account='fixture',books={}}
for i=1,22 do
    compressible.books[i]={bookId=tostring(i),padding=('p'):rep(10000)}
end
wire=encode(compressible,compression)
receive,finish=Transfer.reader(codec,'fixture',compression)
local continuation=receive(wire)
assert(type(continuation)=='function' and not finish(true),'shelf snapshot decoded all large blocks in one call')
assert(drain(continuation) and #finish(true).books==22)
receive,finish=Transfer.reader(codec,'fixture')
assert(not drain(receive(wire)) and not finish(true),'compressed snapshot was accepted without a decoder')
for _,raw in ipairs({'r65537/65537\n','r10/5\n','z1/65537\n','r0/0\n','r1/2\n',
    'z1/4\n1','x1/1\nx','r20/20\ntruncated',wire:sub(3)..'r2/2\nx'}) do
    receive,finish=Transfer.reader(codec,'fixture',compression)
    assert(not drain(receive('z\n'..raw)) or not finish(true),'invalid block was applied')
end
local trials=0
local raw_only={encode=function(bytes) trials=trials+1;return bytes end}
wire=encode(compressible,raw_only)
assert(trials==1 and wire:sub(1,2)=='r\n','low compression gain did not keep the raw stream')
receive,finish=Transfer.reader(codec,'fixture')
assert(receive(wire) and #finish(true).books==22)
wire=encode({account='fixture',books={{n=1},{n=1.25},{n=-0.0}}},nil,true)
assert(wire:match('^r\nH%d+\nB%d+\nb%d+\nb%d+\nend\n$'),
    'sender did not distinguish exact-integer records from legacy values')
receive,finish=Transfer.reader(codec,'fixture')
assert(receive(wire) and #finish(true).books==3)

local downloads={account='fixture',rows={},plans={{kind='selected',record={count=3,saved_only=true}}},matches=('10'):rep(12)}
local padding=('x'):rep(200000)
for i=1,24 do downloads.rows[i]={bookId=tostring(i),padding=padding,_download_standard=true} end
wire=encode(downloads,nil,true,'downloads')
assert(#wire>4*1024*1024 and wire:sub(1,2)=='r\n')
receive,finish=Transfer.reader(codec,'fixture',nil,'downloads')
for offset=1,#wire-4,65536 do
    assert(receive(wire:sub(offset,math.min(offset+65535,#wire-4))))
end
assert(not finish(true),'an incomplete download inventory was displayed')
assert(receive(wire:sub(-4)))
local result=assert(finish(true))
assert(#result.rows==24 and result.rows[24].bookId=='24' and result.rows[24].padding==padding
    and result.plans[1].record.saved_only and result.matches==downloads.matches and not finish(false))
receive,finish=Transfer.reader(codec,'other',nil,'downloads')
assert(not receive(wire:sub(1,1000)) and not finish(true),'download inventory crossed accounts')
receive,finish=Transfer.reader(codec,'fixture',nil,'downloads')
assert(receive('r\nh'..codec:json_encode({account='fixture',counts={d=1,p=0}})..'\n'))
local oversize_piece=('x'):rep(65536)
for _=1,64 do assert(receive(oversize_piece)) end
assert(not receive('x') and not finish(true),'oversized download record was accepted')
local notes={account='fixture',book_id='42',schema=1,fetched_at=1000,reviews={},title_rows={}}
for i=1,130 do notes.reviews[i]={reviewId=tostring(i)} end
notes.reviews[130].padding=padding
wire=encode(notes,nil,false,'notes')
receive,finish=Transfer.reader(codec,'fixture',nil,'notes')
local notes_step=receive(wire:sub(1,-5))
assert(type(notes_step)=='function' and not finish(true),'the notes stream decoded the whole batch at once')
assert(drain(notes_step) and not finish(true),'an unterminated notes snapshot was applied')
assert(drain(receive(wire:sub(-4))))
result=assert(finish(true))
assert(result.book_id=='42' and result.schema==1 and result.fetched_at==1000
    and #result.reviews==130 and result.reviews[130].padding==padding
    and getmetatable(result.title_rows)==array_mt and not result.updated)
receive,finish=Transfer.reader(codec,'fixture',nil,'notes')
assert(not receive('r\nh'..codec:json_encode({account='fixture',counts={v=5001}})..'\n') and not finish(true))
print('PASS: shelf snapshot framing, bounded decoding, raw fallback and account scope')
