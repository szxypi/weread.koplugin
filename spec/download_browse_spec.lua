package.path='./?.lua;'..package.path
local Browse=require('weread.lib.download_browse')

local empty=Browse.new()
assert(Browse.same(empty,Browse.normalize(empty)) and Browse.positions(empty)==empty.unfiltered)
local saved=Browse.normalize{version=1,copy_type='eink',query='离线书',
    unfiltered={all={anchor=8,book_id='9007199254740993',focus_book_id='CB_Test'},
        eink={anchor=-1,book_id='bad\0id'},other={anchor=1}},
    matches={standard={anchor=2,focus_book_id='41'}}}
assert(saved.copy_type=='eink' and saved.query=='离线书' and Browse.positions(saved)==saved.matches)
assert(saved.sort=='title','legacy browse state lost its default order')
assert(saved.unfiltered.all.anchor==8 and saved.unfiltered.all.book_id=='9007199254740993'
    and saved.unfiltered.all.focus_book_id=='CB_Test' and not saved.unfiltered.eink and not saved.unfiltered.other)
assert(saved.matches.standard.focus_book_id=='41')
local copied=Browse.normalize(saved)
assert(Browse.same(saved,copied) and saved~=copied and saved.unfiltered.all~=copied.unfiltered.all)
copied.sort='recent';assert(not Browse.same(saved,copied) and Browse.normalize(copied).sort=='recent')
copied.sort='title'
copied.unfiltered.all.anchor=9;assert(not Browse.same(saved,copied))
copied.query='';copied=Browse.normalize(copied)
assert(next(copied.matches)==nil and Browse.positions(copied)==copied.unfiltered)
for _,bad in ipairs({{version=2,copy_type='all',query=''}, {version=1,copy_type='wrong',query=''},
    {version=1,copy_type='all',query='bad\0search'}, {version=1,copy_type='all',query=string.rep('a',1025)}}) do
    assert(not Browse.normalize(bad))
end
local inventory={
    {bookId='901',title='合成一',author='First Writer',_download_eink=true},
    {bookId='902',title='合成二',author='First Writer',_download_standard=true,_download_eink=true},
    {bookId='903',title='Other',author='Last Writer',_download_standard=true},
    {bookId='CB_Download',title='合成四',author='First Writer',_download_standard=true},
}
assert(not Browse.needs_worker(inventory,'合成 first'))
local flags=Browse.match(inventory,'合成 FIRST')
assert(flags=='1101' and Browse.match(inventory,'cb_download')=='0001')
local matches=assert(Browse.matching(inventory,'合成 FIRST',flags))
assert(#matches==3 and matches[1]==inventory[1] and matches[2]==inventory[2] and matches[3]==inventory[4])
inventory[1].readUpdateTime='90';inventory[2].readUpdateTime=90;inventory[4].readUpdateTime=100
local ordered=Browse.order(matches,'recent')
assert(#ordered==3 and ordered[1]==inventory[4] and ordered[2]==inventory[1] and ordered[3]==inventory[2])
assert(Browse.order(matches,'title')==matches and matches[1]==inventory[1], 'recent sorting changed the inventory order')
local dated={{}, {readUpdateTime='1800000000'}, {readUpdateTime='invalid'},
    {readUpdateTime=1700000000}, {readUpdateTime='1700000000999'}, {readUpdateTime=0}}
local oldest=Browse.order(dated,'oldest')
local newest=Browse.order(dated,'recent')
for i,expected in ipairs({4,5,2,1,3,6}) do assert(oldest[i]==dated[expected]) end
for i,expected in ipairs({2,4,5,1,3,6}) do assert(newest[i]==dated[expected]) end
local restored=Browse.normalize{version=1,copy_type='eink',sort='oldest',query='离线书',matches=saved.matches}
assert(restored.sort=='oldest' and Browse.same(restored,Browse.normalize(restored)))
assert(restored.matches.standard.focus_book_id=='41' and not Browse.same(saved,restored))
local authors={{author='\t'}, {author='　aNNE '}, {authors='Anne'}, {author='Bea'}, {author=false}}
local ascending=Browse.order(authors,'author_asc')
local descending=Browse.order(authors,'author_desc')
for i,expected in ipairs({2,3,4,1,5}) do assert(ascending[i]==authors[expected]) end
for i,expected in ipairs({4,2,3,1,5}) do assert(descending[i]==authors[expected]) end
for _,order in ipairs({'author_asc','author_desc'}) do
    local state=Browse.normalize{version=1,copy_type='standard',sort=order,query=''}
    assert(state.sort==order)
end
assert(Browse.filter(matches,'all')==matches and #Browse.filter(matches,'eink')==2)
local both=Browse.filter(matches,'both')
assert(#both==1 and both[1]==inventory[2] and #Browse.filter(matches,'standard')==2)
local retained={bookId='905',_retained_epub=true}
local retained_and_eink={bookId='906',_retained_epub=true,_download_eink=true}
local earlier={retained,retained_and_eink}
local standard=Browse.filter(earlier,'standard')
assert(#standard==2 and standard[1]==retained and standard[2]==retained_and_eink)
local mixed=Browse.filter(earlier,'both')
assert(#mixed==1 and mixed[1]==retained_and_eink and #Browse.filter(earlier,'saved_text')==0)
assert(Browse.matching(inventory,'',Browse.match(inventory,''))==inventory)
for _,invalid in ipairs({'110','11010','1x01',''}) do assert(not Browse.matching(inventory,'query',invalid)) end
assert(not Browse.matching(inventory,'','0000'))
local large={}
for index=1,129 do large[index]=inventory[1] end
assert(Browse.needs_worker(large,'合成') and not Browse.needs_worker(large,''))
assert(Browse.needs_worker({{bookId='904',title=string.rep('长',22000)}},'长'))
print('download_browse_spec: separate filter positions, exact book IDs and malformed state passed')
