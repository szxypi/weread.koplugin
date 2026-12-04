-- Prepare one synthetic native chapter in the installed-plugin profile.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
package.path=assert(arg[1])..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):wrap({});G_defaults=require('luadefaults'):open()
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local home=assert(os.getenv('KO_HOME'));local dir=home..'/weread';assert(require('libs/libkoreader-lfs').mkdir(dir))
local scope={vid=input.credentials.vid,epoch=1}
local settings={data_dir=dir,cache_dir=dir,mock_endpoint=input.mock_endpoint,
    get=function(_,_,default) return default end,get_auth_scope=function() return scope end,auth_scope_matches=function(_,s) return s==scope end}
local store={read=function() return input.credentials,1,nil,false end}
local Access=require('weread.lib.native_read_access');local original=Access.capture
Access.capture=function(s,existing) return original(s,existing or store) end
local selected=assert(Access.capture(settings));local client=require('weread.lib.client'):new(settings)
local auth=require('weread.lib.native_authorization'):new(client,{expected_vid=scope.vid,
    is_current=function() return Access.matches(settings,selected) end})
local catalog=require('weread.lib.native_book_catalog').read(auth,input.credentials,'42','native_catalog');auth:cancel()
local row=assert(catalog.reading_chapters[1])
assert(row.chapterUid=='37' and (input.unindexed and row.chapterIdx==nil or not input.unindexed and row.chapterIdx==1))
row.catalog_order=1;row.catalog_count=#catalog.reading_chapters;row.catalog_next=catalog.reading_chapters[2] and catalog.reading_chapters[2].chapterUid
local expected={book_id='42',chapter_uid='37',book_version=catalog.version,
    reading_catalog_sha256=catalog.reading_digest,access_fingerprint=selected.fingerprint}
local result=assert(require('weread.lib.native_direct_reader').build(client,settings,
    {book_id='42',title='Synthetic',author='Fixture'},row,expected,{is_current=function() return true end}))
local second
if input.alternate_source then
    second=assert(require('weread.lib.native_direct_reader').build(client,settings,
        {book_id='42',title='Alternate synthetic edition label',author='Fixture'},row,expected,
        {is_current=function() return true end})).path
    assert(second~=result.path)
elseif input.mode=='cross_cached' then
    local next_row=assert(catalog.reading_chapters[2]);assert(next_row.chapterUid=='38' and next_row.downloadable)
    next_row.catalog_order=2;next_row.catalog_count=#catalog.reading_chapters;next_row.catalog_prev=row.chapterUid
    local next_expected={book_id='42',chapter_uid='38',book_version=catalog.version,
        reading_catalog_sha256=catalog.reading_digest,access_fingerprint=selected.fingerprint}
    second=assert(require('weread.lib.native_direct_reader').build(client,settings,
        {book_id='42',title='Synthetic',author='Fixture'},next_row,next_expected,{is_current=function() return true end})).path
end
print('WEREAD_POSITION_PREPARED='..json.encode{path=result.path,second=second})
