package.path='./?.lua;'..package.path
local Search=require('weread.lib.category_search')
local labels={ranks='Book rankings',categories='Browse categories'}
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function row(id,title,children)
    return {id=id,title=title,children=children or {}}
end
local data={ranks={row('rising','Fiction')},categories={row('100','Literature',{
    row('101','Fiction'),row('102','Children',{row('103','Fiction')}),
})}}
expect(not Search.needs_worker(data,labels),'small catalogue needed a subprocess')
local flags=Search.match(data,labels,'literature fiction')
expect(flags=='00101','rank and descendant matching changed')
local items=assert(Search.rows(data,labels,flags))
expect(#items==2 and items[1].entry.id=='101' and items[2].entry.id=='103','result order or identity changed')
expect(items[2].text=='Fiction  ·  Browse categories › Literature › Children','parent path changed')
local lazy=assert(Search.rows(data,labels,flags,true))
expect(not lazy[2].text and lazy[2].text_func()==items[2].text,'lazy label changed the visible text')
for _,invalid in ipairs({'0010','001010','0010x',string.rep('0',5001)}) do
    expect(not Search.rows(data,labels,invalid,true),'invalid worker reply was accepted')
end
local long_children={}
for i=1,20 do long_children[i]=row(tostring(i),'Book '..i) end
local long={ranks={},categories={row('100',string.rep('x',4096),long_children)}}
expect(Search.needs_worker(long,labels),'few rows with long parent paths were treated as a short search')
local many={ranks={},categories={}}
for i=1,5000 do many.categories[i]=row(tostring(i),'Fiction '..i) end
expect(Search.needs_worker(many,labels),'large catalogue did not use a worker')
flags=Search.match(many,labels,'FICTION')
expect(#flags==5000 and not flags:find('0',1,true),'all results were truncated or case matching failed')
items=assert(Search.rows(many,labels,flags,true))
expect(#items==5000 and items[5000].entry.id=='5000'
    and items[5000].text_func()=='Fiction 5000  ·  Browse categories','last result or focus text was lost')
print('PASS: public category search ('..checks..' checks)')
