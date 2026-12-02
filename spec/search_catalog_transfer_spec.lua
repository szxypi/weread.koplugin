package.path='./?.lua;'..package.path
local Transfer=require('weread.lib.search_catalog_transfer')

-- Fixture tokens let the ordinary Lua suite check framing without KOReader's
-- JSON module. The long-book integration uses the real JSON codec.
local codec,objects={},{}
function codec:json_encode(value)
    objects[#objects+1]=value
    local padding=type(value.title)=='string' and #value.title or 0
    for _,row in ipairs(value) do
        padding=padding+(type(row)=='table' and type(row.title)=='string' and #row.title or 0)
    end
    return tostring(#objects)..('x'):rep(padding)
end
function codec:json_decode(token)
    return objects[tonumber(token:match('^%d+'))]
end
local function record(tag,value) return tag..codec:json_encode(value)..'\n' end
local function drain(result)
    while type(result)=='function' do result=result() end
    return result
end
local function write(result,previous)
    local blocks={}
    assert(Transfer.write(codec,result,function(block) blocks[#blocks+1]=block;return true end,previous))
    return table.concat(blocks)
end
local function read(wire,step,previous)
    local receive,finish=Transfer.reader(codec,previous)
    for offset=1,#wire,step do assert(drain(receive(wire:sub(offset,offset+step-1)))) end
    assert(not finish(false))
    return assert(finish(true))
end

local catalog,entries={},{}
for index=1,70 do
    local uid=index==70 and '9007199254740993' or tostring(index)
    catalog[index]={chapterUid=uid,title='标题 📖 '..index,level=1,saved_text=index==1 or nil}
    entries[index]={uid=uid,paths={'/book.epub'},title=catalog[index].title}
end
catalog[1].title=('a'):rep(20000)
catalog[2].title=('b'):rep(9000)
catalog[3].title=('c'):rep(9000)
entries[1].checkpoint={kind='selected',revision=('a'):rep(32),index=1}
local payload={chapters=catalog,queue=entries,full='/book.epub',missing=2,total=72,catalog_from_download=true}
local wire=write(payload)
assert(wire:find('\nC',1,true) and wire:find('\nc',1,true) and wire:find('\nQ',1,true))
for line in wire:gmatch('[^\n]+\n') do
    if line:match('^[CQ]') then assert(#line<=Transfer.MAX_BATCH_LINE) end
end
local receive,finish=Transfer.reader(codec)
local continuation=receive(wire)
assert(type(continuation)=='function' and not finish(true),'published a catalog without yielding')
assert(drain(continuation) and #finish(true).queue==#entries)
for _,step in ipairs({29,16384,65536}) do
    local received=read(wire,step)
    assert(received.chapters[1].saved_text and received.chapters[1].title==catalog[1].title)
    assert(#received.queue==70 and received.total==72 and received.catalog_from_download)
    for index,entry in ipairs(received.queue) do
        assert(entry.uid==entries[index].uid and entry.title==catalog[index].title)
        assert(entry.paths[1]=='/book.epub' and received.titles[entry.uid]==entry.title)
    end
    assert(received.queue[1].checkpoint.revision==entries[1].checkpoint.revision)
end

local shared={'/book.epub','/backup.epub'}
local compact={chapters={catalog[1],catalog[2],catalog[3]},full=shared[1],alternate_full=shared[2],
    shared_paths=shared,missing=0,total=3}
compact.queue={
    {uid=catalog[1].chapterUid,paths=shared},
    {uid=catalog[2].chapterUid,paths={'/local.epub',shared[1],shared[2]}},
    {uid=catalog[3].chapterUid,paths=shared,checkpoint=entries[1].checkpoint},
}
local shared_plan=read(write(compact),29)
assert(shared_plan.queue[1].paths==shared_plan.queue[3].paths)
assert(table.concat(shared_plan.queue[3].paths,',')=='/book.epub,/backup.epub')
assert(table.concat(shared_plan.queue[2].paths,',')=='/local.epub,/book.epub,/backup.epub')
assert(shared_plan.queue[3].checkpoint==entries[1].checkpoint)

local archived_payload={chapters={{chapterUid='1',title='Current'}},missing=1,missing_catalog=0,total=3,
    queue={{uid='1',title='Current',paths={'/one.epub'}},
        {uid='2',title='Saved old chapter',paths={'/previous.epub'}}}}
local archived=read(write(archived_payload),7)
assert(archived.missing==1 and archived.missing_catalog==0 and #archived.chapters==1
    and not archived.queue[1].outside_catalog and archived.queue[2].outside_catalog
    and archived.queue[2].title=='Saved old chapter' and archived.queue[2].paths[1]=='/previous.epub')

local older_checkpoint={kind='standard',revision=('b'):rep(32),slot=('c'):rep(64),index=2,previous_version=7}
local editions={chapters={{chapterUid='1',title='Current'}},full='/book.epub',missing=0,total=2,
    queue={{uid='1',title='Current',paths={'/one.epub'}},
        {uid='1',title='Earlier',paths={},checkpoint=older_checkpoint,previous_version=7}}}
local edition_plan=read(write(editions),7)
assert(edition_plan.queue[2].outside_catalog and edition_plan.titles['1']=='Current'
    and edition_plan.queue[2].title=='Earlier' and edition_plan.queue[2].checkpoint==older_checkpoint)
local edition_scan={full=editions.full,queue=edition_plan.queue,discovered=true,discovery_incomplete=false,missing=0,total=2}
local scanned=read(write(edition_scan,edition_plan.queue),7,edition_plan.queue)
assert(scanned.queue[1].paths[1]=='/one.epub' and #scanned.queue[2].paths==0
    and scanned.queue[2].checkpoint.previous_version==7)
editions.queue[2].paths={'/earlier.epub'}
editions.queue[3]={uid='1',title='Oldest',paths={'/oldest.epub'},previous_version=6}
editions.total=3
local retained=read(write(editions),7)
assert(retained.queue[2].paths[1]=='/earlier.epub' and retained.queue[2].checkpoint==older_checkpoint
    and retained.queue[3].previous_version==6 and retained.queue[3].outside_catalog
    and not retained.queue[3].checkpoint and retained.titles['1']=='Current')
edition_scan.queue,edition_scan.total=retained.queue,3
local retained_after_index=read(write(edition_scan,retained.queue),7,retained.queue)
assert(retained_after_index.queue[2].paths[1]=='/earlier.epub'
    and retained_after_index.queue[3].paths[1]=='/oldest.epub' and retained_after_index.queue[3].previous_version==6)
assert(not require('weread.lib.cached_book_search').valid_checkpoint({
    kind=older_checkpoint.kind,revision=older_checkpoint.revision,index=2,previous_version=7,
}))

local previous={{uid='1',title='Old chapter',paths={'/legacy.epub'},checkpoint=entries[1].checkpoint}}
local discovered={queue={{uid='1',title='Old chapter',archive={uid='1'}},
    {uid='2',title='New chapter',archive={uid='2'}}},
    full='/book.epub',missing=0,total=2,discovered=true,discovery_incomplete=false}
local restored=read(write(discovered,previous),3,previous)
assert(restored.discovered and restored.queue[1].archive.uid=='1' and restored.queue[1].paths==previous[1].paths)
assert(restored.queue[2].title=='New chapter' and restored.queue[2].paths[1]=='/book.epub')
assert(not restored.queue[1].outside_catalog and restored.queue[2].outside_catalog)

local copies={{uid='1',title='Mapped',paths={'/chapter.epub','/book.epub','/backup.epub'}}}
local alternate={queue={{uid='1',title='Mapped',archive={uid='1',copy=2}},
    {uid='2',title='From backup',archive={uid='2',copy=2}}},
    full='/book.epub',alternate_full='/backup.epub',missing=0,total=2,discovered=true,discovery_incomplete=false}
local merged=read(write(alternate,copies),7,copies)
assert(merged.alternate_full=='/backup.epub' and merged.queue[1].archive.copy==2)
assert(table.concat(merged.queue[1].paths,',')=='/chapter.epub,/backup.epub,/book.epub')
assert(table.concat(merged.queue[2].paths,',')=='/backup.epub,/book.epub')

local valid_header=record('h',{chapters=1})
local valid_row=record('c',catalog[2])
local too_many={}
for i=1,Transfer.MAX_BATCH_ROWS+1 do too_many[i]=catalog[i+3] end
local header=record('h',{entries=2,missing=0,total=2})
local one={uid='1',title='Chapter',paths={'/book.epub'}}
for _,invalid in ipairs({
    valid_header..valid_row,
    valid_header..'end\n',
    valid_header..valid_row..'end\ntrailing',
    valid_header..record('C',{})..'end\n',
    valid_header..record('C',{catalog[2],extra=true})..'end\n',
    valid_header..record('C',too_many)..'end\n',
    valid_header..record('C',{catalog[1]})..'end\n',
    valid_header..record('C',{false})..'end\n',
    header..record('Q',{one,one})..'end\n',
    record('h',{entries=1,missing=0,total=1,shared_paths=true})..record('q',{uid='1',title='Chapter'})..'end\n',
    record('h',{chapters=1,entries=1,missing=0,total=1,full='/book.epub',shared_paths=true})
        ..valid_row..record('q',{uid='wrong',index=1})..'end\n',
}) do
    receive,finish=Transfer.reader(codec)
    drain(receive(invalid))
    assert(not finish(true),'an invalid stream published a catalog')
end
assert(read(write({chapters={catalog[2]}}),7).queue==nil)
assert(not Transfer.write(codec,{chapters={{title=('x'):rep(128*1024)}}},function() return true end))
assert(not Transfer.write(codec,payload,function() return false end))
print('search_catalog_transfer_spec: bounded batches, fragmented frames and cancellation')
