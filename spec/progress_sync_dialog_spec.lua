package.path='./?.lua;'..package.path
package.preload['ui/widget/confirmbox']=function() return {new=function(_,value) return value end} end
package.preload['ui/widget/infomessage']=function() return {new=function(_,value) return value end} end
local shown
package.preload['ui/uimanager']=function() return {show=function(_,value) shown=value end} end
package.preload['ffi/util']=function() return {template=function(value,...)
    local insert={...}
    return (value:gsub('%%(%d+)',function(index) return insert[tonumber(index)] end))
end} end
package.loaded.gettext={current_lang='zh_CN'}

local dialog=require('weread.ui.progress_sync_dialog')
dialog.notify('upload_failed',{error='source_initial_time_unverified'})
assert(shown and shown.text=='微信读书已记录本书的阅读、听书或录制时长，但尚无章节位置，暂不支持此状态下的首次同步。本机阅读位置已保留，未上传任何进度。',
    'first-sync restriction was not explained in Chinese')
dialog.notify('local_unavailable',{error='partial_combined_book'})
assert(shown.text=='无法确认此合并文件与完整书籍一致，本次阅读暂不进行进度同步，原有位置已保留。',
    'partial combined-book synchronization restriction was not explained')
dialog.notify('local_unavailable',{error='retained_chapter'})
assert(shown.text:find('以前下载的章节副本',1,true),'the previous chapter notice was not displayed')
local choice={book_title='测试书',local_position={percent=25},remote_position={percent=25},
    local_chapter_title='雨夜',remote_chapter_title='雨夜',source_order='remote_ahead'}
dialog.show_choice(choice)
assert(shown.text:find('KOReader：25% · 雨夜\n微信读书：25% · 雨夜 · 原文位置较后',1,true),
    'equal percentages did not distinguish the later original text position')
choice.source_conflict=true;choice.source_order='local_ahead'
dialog.show_choice(choice)
assert(shown.text:find('KOReader：25% · 雨夜 · 原文位置较后\n选中的云端位置：25% · 雨夜',1,true),
    'a disagreement between cloud sources hid the current chapter or position order')
choice.source_order=nil;choice.remote_chapter_title=string.rep('章',60)..'末'
dialog.show_choice(choice)
assert(shown.text:find('KOReader：25% · 雨夜',1,true) and #shown.text<270 and shown.text:find('…',1,true)
    and not shown.text:find('原文位置较后',1,true),'long titles or unavailable ordering made the dialog misleading')
package.loaded.gettext.current_lang='en'
dialog.notify('upload_failed',{error='source_initial_time_unverified'})
assert(shown.text:find('no chapter position',1,true) and shown.text:find('nothing was uploaded',1,true),
    'first-sync restriction was not explained in English')
dialog.show_choice({book_title='Fixture',local_position={percent=39},remote_position={percent=37},
    local_chapter_title='Chapter One',remote_chapter_title='Chapter Two',source_order='remote_ahead'})
assert(shown.text:find('WeRead: 37% · Chapter Two · Later in the text',1,true),
    'English labels did not explain the text order when percentages disagree')
print('progress_sync_dialog_spec: sync notices and source position choices displayed in Chinese and English')
