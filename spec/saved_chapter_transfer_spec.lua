package.path = './?.lua;' .. package.path
local Transfer = require('weread.lib.saved_chapter_transfer')

local payload = {revision=('a'):rep(32),edition=4,suggested=3,verification='01?\n1:2:300:40:41\n'..('a'):rep(64)..'\n/cache/含空格\n原书.epub',rows={
    {chapterUid='9007199254740993', title='两行\n正文\0和表情 📖', position=4,
        cached_path='/cache/含空格\n原书.epub'},
    {chapterUid='CB_legacy', title='Recovered chapter'},
    {chapterUid='6', title='暂存正文', position=9, checkpoint=true},
    {chapterUid='3', title='较早的 EPUB', position=2, cached_path='/cache/earlier.epub',retained_stamp='1:2:300:40:41'},
}}
local blocks = {}
assert(Transfer.write(payload, function(block) blocks[#blocks+1]=block;return true end))
local wire = table.concat(blocks)
for width=1,#wire do
    local receive, finish = Transfer.reader()
    for offset=1,#wire,width do assert(receive(wire:sub(offset,offset+width-1))) end
    local result = assert(finish(true))
    local rows = result.rows
    assert(result.verification==payload.verification and result.suggested==payload.suggested and result.revision==payload.revision and result.edition==payload.edition)
    assert(#rows==4 and not finish(false))
    for index,expected in ipairs(payload.rows) do
        for key,value in pairs(expected) do assert(rows[index][key]==value,key) end
    end
    assert(not rows[2].position and not rows[2].cached_path and not rows[2].checkpoint and not rows[3].cached_path)
end

local title = ('长旧标题\n'):rep(700000)
local receive, finish = Transfer.reader()
local written = 0
assert(Transfer.write({rows={{chapterUid='0',title=title}}},function(block)
    written=written+#block
    for offset=1,#block,8192 do assert(receive(block:sub(offset,offset+8191))) end
    return true
end))
assert(written>8*1024*1024 and finish(true).rows[1].title==title,'long title did not survive incremental transfer')

for _,raw in ipairs({'','1 2 0 1 0\n1z','1 2 0 1 1\n1z\n','mi','end\nextra','end\nend\n',
    ('9'):rep(65),'0 1 0 0 0\n','129 1 0 0 0\n','1 9007199254740992 0 0 0\n',
    '1 1 0 0 0\n1xmissing\n','1 1 1 4 1\n1xyend\n','1 1 0 0 2\n1xend\n',
    '1 1 1 4 1 9\n1xy1:2:3:4:5end\n','1 1 0 0 0 9\n1x1:2:3:4:5end\n',
    '1 1 1 0 0 1\n1xyZend\n',
    'verify 0\nend\n','verify 100000\nend\n','verify 2\nx','verify 1\nxverify 1\nyend\n',
    'catalog abc\nend\n','catalog '..('a'):rep(32)..'\nend\n','suggest 0\nend\n','suggest 1\nend\n','1 1 0 0 0\n1xsuggest 2\nend\n',
    '1 1 0 0 0\n1xsuggest 1\nsuggest 1\nend\n','1 1 0 0 0\n1xsuggest 1\n1 1 0 0 0\n2yend\n'}) do
    receive,finish=Transfer.reader()
    assert(not receive(raw) or not finish(true),'incomplete or malformed stream was published')
end
receive,finish=Transfer.reader()
assert(receive('missing\n') and finish(true).missing)
receive,finish=Transfer.reader()
assert(receive('end\n') and #finish(true).rows==0)
receive,finish=Transfer.reader()
assert(Transfer.write({rows={},revision=payload.revision,edition=4},receive))
local empty=assert(finish(true),'an empty verified catalog must reach the on_empty fallback')
assert(#empty.rows==0 and not empty.revision)
local writes=0
assert(not Transfer.write(payload,function() writes=writes+1;return false end) and writes==1)
print('PASS: saved chapter transfer preserves bytes, long titles and terminal state')
