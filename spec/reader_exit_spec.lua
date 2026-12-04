package.path='./?.lua;'..package.path
local Exit = require('weread.ui.reader_exit')
local fm, top = {}, nil
package.loaded['apps/filemanager/filemanager'] = fm
package.loaded['ui/uimanager'] = {getTopmostVisibleWidget=function() return top end}

local function profile(account, epoch)
    return {
        library_db={accountKey=function() return account end},
        settings={
            get=function(_, name) assert(name=='auth_epoch'); return epoch end,
            get_auth_scope=function() if account then return {vid=account,epoch=epoch} end end,
            auth_scope_matches=function(_, scope) return account==scope.vid and epoch==scope.epoch end,
        },
    }
end

local function fixture(account)
    local doc = {file='/books/本机 EPUB.epub'}
    local before, after = profile(account, 7), profile(account, 7)
    local reader = {document=doc}
    local counts = {closed=0, home=0, files=0}
    before.ui, before._device_epub_document = reader, doc
    fm.instance, top = nil, reader
    function reader:onClose(refresh)
        assert(refresh==false)
        counts.closed = counts.closed+1
        self.document, top = nil, nil
    end
    function fm:showFiles()
        counts.files = counts.files+1
        self.instance = {weread=after}
        top = self.instance
    end
    function after:launch() counts.home=counts.home+1 end
    local snapshot = {document=doc,account=account,epoch=7}
    local scope = before.settings:get_auth_scope()
    return function() return Exit.close(before,reader,scope,snapshot) end, before, after, counts
end

for _, account in ipairs({false, 'first'}) do
    local close, _, _, counts = fixture(account or nil)
    assert(close() and counts.closed==1 and counts.home==1 and counts.files==1)
    assert(not close() and counts.closed==1 and counts.home==1)
end
for _, change in ipairs({
    function(host) host.ui.document={file=host.ui.document.file} end,
    function(host) host._device_epub_document=nil end,
    function(host) host._weread_suspended=true end,
    function(host) host.library_db=profile('new',7).library_db end,
    function(host) host.settings=profile(nil,8).settings end,
    function(host) host.settings.get_auth_scope=function(_,disk) return disk and {vid='new'} or nil end end,
    function() top={} end,
}) do
    local close, host, _, counts = fixture()
    change(host)
    assert(not close() and counts.closed==0 and counts.files==0 and counts.home==0)
end
for _, change in ipairs({
    function(after) after.library_db=profile('new',7).library_db end,
    function(after) after.settings=profile(nil,8).settings end,
    function(after) after._weread_suspended=true end,
    function() local show=fm.showFiles; function fm:showFiles() show(self); top={} end end,
}) do
    local close, _, after, counts = fixture()
    change(after)
    assert(close() and counts.closed==1 and counts.home==0)
end
do
    local close, host, _, counts = fixture()
    local original = host.ui.onClose
    function host.ui:onClose(refresh) original(self, refresh); top={} end
    assert(close() and counts.closed==1 and counts.files==0 and counts.home==0)
end
print('reader_exit_spec: saved native close and scoped local EPUB home return passed')
