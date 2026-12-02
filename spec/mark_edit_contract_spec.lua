package.path='./?.lua;'..package.path
local F=require('spec.helpers.mark_edit_fixture');local C=require('weread.lib.mark_edit_contract')
local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
local codec=F.codec();local snapshot=F.snapshot(codec);local ref=F.reference()
local imported=F.clone(snapshot);imported.book_id='CB_Synthetic';imported.marks.book_id='CB_Synthetic';imported.thoughts.book_id='CB_Synthetic'
local imported_ref=F.clone(ref);imported_ref.source.book_id='CB_Synthetic'
local imported_plan=C.make(codec,imported,'create',imported_ref,{bookId='CB_Synthetic',version=77})
expect(C.validate_body('create',imported_plan.body) and C.validate_metadata(imported_plan.metadata),'verified imported highlight plan rejected')
local zero_plan=C.make(codec,imported,'create',imported_ref,{bookId='CB_Synthetic',version=0})
expect(zero_plan.body.bookVersion==0 and C.validate_body('create',zero_plan.body),'zero-version imported highlight rejected')
expect(not pcall(C.make,codec,snapshot,'create',ref,{bookId='900001',version=0}),'zero-version numeric highlight accepted')
expect(imported_plan.body.style==1 and imported_plan.body.colorStyle==0,'default imported style changed')
local imported_created=F.created(codec,imported)
expect(C.check(imported_created,imported_plan.metadata),'imported creation was not independently confirmed')
for style=0,2 do
    for color=0,5 do
        local initial=C.make(codec,imported,'create',imported_ref,{bookId='CB_Synthetic',version=77},style,color)
        local before=F.clone(imported_created);before.marks.updated[2].style=style;before.marks.updated[2].colorStyle=color
        expect(C.check(before,initial.metadata),'imported initial style/color was not confirmed')
        local next_style=(style+1)%3;local changed_style=C.make(codec,before,'style',before.marks.updated[2],nil,next_style)
        local after_style=F.clone(before);after_style.marks.updated[2].style=next_style
        expect(C.validate_metadata(changed_style.metadata) and C.check(after_style,changed_style.metadata) and not C.check(before,changed_style.metadata),
            'imported style update was not confirmed')
        local next_color=(color+1)%6;local changed_color=C.make(codec,before,'color',before.marks.updated[2],nil,nil,next_color)
        local after_color=F.clone(before);after_color.marks.updated[2].colorStyle=next_color
        expect(C.validate_metadata(changed_color.metadata) and C.check(after_color,changed_color.metadata) and not C.check(before,changed_color.metadata),
            'imported color update was not confirmed')
    end
end
for _i,style in ipairs({0,2}) do
    local change=C.make(codec,imported_created,'style',imported_created.marks.updated[2],nil,style)
    local result=F.clone(imported_created);result.marks.updated[2].style=style
    expect(C.validate_metadata(change.metadata) and C.check(result,change.metadata) and not C.check(imported_created,change.metadata),
        'imported style change was not independently confirmed')
end
local imported_delete=C.make(codec,imported_created,'delete',imported_created.marks.updated[2])
expect(C.validate_metadata(imported_delete.metadata) and C.check(imported,imported_delete.metadata),'imported deletion was not independently confirmed')
local foreign=F.clone(imported_ref);foreign.source.book_id='CB_Other'
expect(not pcall(C.make,codec,imported,'create',foreign,{bookId='CB_Synthetic',version=77}),'foreign imported reference accepted')
local plan=C.make(codec,snapshot,'create',ref,{bookId='900001',version=77})
expect(C.validate_body('create',plan.body) and C.validate_metadata(plan.metadata),'valid creation rejected')
expect(plan.body.chapterIdx==nil and type(plan.body.chapterUid)=='number','guessed native index or wrong UID type')
expect(not C.check(snapshot,plan.metadata),'baseline confirmed creation')
local created=F.created(codec,snapshot);local yes,key=C.check(created,plan.metadata)
expect(yes and key=='synthetic-new-highlight','exact creation not confirmed')
local Style=require('weread.lib.mark_style')
for _i,style in ipairs({0,1,2}) do
    local initial=C.make(codec,snapshot,'create',ref,{bookId='900001',version=77},style)
    local observed=F.clone(created);observed.marks.updated[2].style=style
    expect(initial.body.style==style and C.check(observed,initial.metadata),'initial style was not bound to request and readback')
    observed.marks.updated[2].style=(style+1)%3
    expect(not C.check(observed,initial.metadata),'another initial style was confirmed')
end
for _i,invalid in ipairs({-1,3,'2',true,.5}) do
    expect(not pcall(C.make,codec,snapshot,'create',ref,{bookId='900001',version=77},invalid),'invalid initial style accepted')
    expect(Style.default({get=function() return invalid end})==1,'invalid default style did not fall back to marker')
end
expect(Style.default({get=function() return 0 end})==0,'straight default treated as absent')
expect(Style.default({get=function() return nil end})==1,'missing default did not preserve marker')
for _i,name in ipairs({'markText','range','chapterUid','type','style','colorStyle'}) do
    local changed=F.clone(created);changed.marks.updated[2][name]=name=='chapterUid' and 9 or 'changed'
    expect(not C.check(changed,plan.metadata),'changed new row confirmed: '..name)
end
for _i,name in ipairs({'markText','range','chapterUid','createTime'}) do
    local changed=F.clone(created);changed.marks.updated[1][name]=name=='chapterUid' and 9 or 'changed'
    expect(not C.check(changed,plan.metadata),'original mark change hidden: '..name)
end
local altered=F.clone(created);altered.thoughts.reviews[1].content='External edit'
expect(not C.check(altered,plan.metadata),'thought mutation hidden')
altered=F.clone(created);altered.marks.chapters[1]={chapterUid=2,title='Selected chapter'}
expect(C.check(altered,plan.metadata),'new selected chapter descriptor rejected')
altered.marks.chapters[2]={chapterUid=999,title='Unrelated chapter'}
expect(not C.check(altered,plan.metadata),'unrelated new descriptor accepted')
altered=F.clone(created);altered.marks.updated[3]=F.clone(altered.marks.updated[2]);altered.marks.updated[3].bookmarkId='second-new'
expect(not C.check(altered,plan.metadata),'duplicate creation accepted')
local deletion=C.make(codec,created,'delete',created.marks.updated[2])
local Draft=require('weread.lib.mark_draft')
local delete_reference=assert(Draft.deletion_reference('delete',created.marks.updated[2]))
local staged_deletion=C.make(codec,created,'delete',delete_reference)
expect(staged_deletion.metadata.request_hash==deletion.metadata.request_hash and C.check(snapshot,staged_deletion.metadata),
    'the saved deletion must identify exactly the same highlight and confirmation')
local changed_target=F.clone(created);changed_target.marks.updated[2].style=2
expect(not pcall(C.make,codec,changed_target,'delete',delete_reference),'the saved deletion accepted an externally edited highlight')
expect(not pcall(C.make,codec,snapshot,'delete',delete_reference),'the saved deletion accepted a removed highlight')
local long_target=F.clone(created)
long_target.marks.updated[2].markText=string.rep('墨水屏😀',6000)
local long_reference=assert(Draft.deletion_reference('delete',long_target.marks.updated[2]))
expect(#long_reference.markText<=640 and C.check(snapshot,C.make(codec,long_target,'delete',long_reference).metadata),
    'a long quote was not bounded without losing deletion verification')
long_target.marks.updated[2].markText=long_target.marks.updated[2].markText..'Changed beyond the preview'
expect(not pcall(C.make,codec,long_target,'delete',long_reference),'the deletion only checked its shortened preview')
local styling=C.make(codec,created,'style',created.marks.updated[2],nil,2)
local appearance_ref=assert(Draft.appearance_reference(created.marks.updated[2]))
local appearance=C.make(codec,created,'appearance',appearance_ref,nil,2,4)
expect(C.validate_metadata(appearance.metadata) and appearance.body.style==2 and appearance.body.colorStyle==4,
    'saved appearance lost part of the chosen style and color')
local restyled=F.clone(created);restyled.marks.updated[2].style=2
expect(not C.check(restyled,appearance.metadata),'a style-only write confirmed the combined change')
restyled.marks.updated[2].colorStyle=4
expect(C.check(restyled,appearance.metadata),'the exact style and color were not confirmed')
expect(not pcall(C.make,codec,restyled,'appearance',appearance_ref,nil,0,3),
    'the draft was applied to an externally edited cloud highlight')
expect(not pcall(C.make,codec,created,'appearance',appearance_ref,nil,1,0),'unchanged appearance made a write plan')
local imported_appearance=F.clone(imported_created);imported_appearance.marks.updated[2].style=2;imported_appearance.marks.updated[2].colorStyle=4
expect(C.check(imported_appearance,C.make(codec,imported_created,'appearance',appearance_ref,nil,2,4).metadata),
    'the saved appearance could not be verified for an imported mark')
local staged_value=codec:json_encode({reference=appearance_ref,direct=false,style=2,color=4})
local staged={book_id='900001',operation='appearance',content=staged_value,reference_id=appearance_ref.bookmarkId,
    base_hash=require('weread.lib.crypto').sha256_hex(staged_value),token=string.rep('a',32)}
local locked={save_draft=function() return nil,'storage' end,delete_draft=function() return false,'storage' end}
local updated,cleared=Draft.update_appearance(locked,codec,staged,0,4)
expect(not updated and not cleared,'saving to a locked journal reported that the appearance was discarded')
updated,cleared=Draft.update_appearance(locked,codec,staged,appearance_ref.style,appearance_ref.colorStyle)
expect(not updated and not cleared,'restoring the original values discarded a locked appearance draft')
for color=0,5 do
    local initial=C.make(codec,snapshot,'create',ref,{bookId='900001',version=77},2,color)
    local observed=F.clone(created);observed.marks.updated[2].style=2;observed.marks.updated[2].colorStyle=color
    expect(C.check(observed,initial.metadata),'initial palette value not bound to readback')
    local changed=C.make(codec,created,'color',created.marks.updated[2],nil,nil,color==0 and 1 or color)
    local expected=F.clone(created);expected.marks.updated[2].colorStyle=color==0 and 1 or color
    expect(changed.body.style==1 and C.check(expected,changed.metadata),'color update did not preserve style')
    expected.marks.updated[2].style=2
    expect(not C.check(expected,changed.metadata),'color update hid a style change')
end
for _i,invalid in ipairs({-1,6,'2',true,.5}) do
    expect(not pcall(C.make,codec,created,'color',created.marks.updated[2],nil,nil,invalid),'invalid color accepted')
    expect(not pcall(C.make,codec,snapshot,'create',ref,{bookId='900001',version=77},1,invalid),'invalid initial color accepted')
end
expect(not pcall(C.make,codec,created,'color',created.marks.updated[2],nil,nil,0),'unchanged color dispatched')
expect(C.validate_body('style',styling.body) and C.validate_metadata(styling.metadata),'valid style plan rejected')
local styled=F.clone(created);styled.marks.updated[2].style=2
expect(C.check(styled,styling.metadata) and not C.check(created,styling.metadata),'style-only readback failed')
for _i,name in ipairs({'colorStyle','markText','range','createTime','bookmarkId'}) do
    local changed=F.clone(styled);changed.marks.updated[2][name]=name=='colorStyle' and 3 or 'changed'
    expect(not C.check(changed,styling.metadata),'style confirmation hid another changed field: '..name)
end
local style_linked=F.clone(created);style_linked.thoughts.reviews[1].chapterUid=2;style_linked.thoughts.reviews[1].range=ref.range
expect(pcall(C.make,codec,style_linked,'style',style_linked.marks.updated[2],nil,0),'style change blocked by linked thought')
for _i,invalid in ipairs({-1,3,'2',true}) do expect(not pcall(C.make,codec,created,'style',created.marks.updated[2],nil,invalid),'invalid style accepted') end
expect(not pcall(C.make,codec,created,'style',created.marks.updated[2],nil,1),'unchanged style dispatched')
expect(not C.validate_body('style',{bookmarkId='new',style=2,colorStyle=0,range='1-2'}),'style write added source fields')
expect(C.validate_body('delete',deletion.body) and C.check(snapshot,deletion.metadata),'exact deletion failed')
expect(not C.check(created,deletion.metadata),'remaining mark confirmed deletion')
local with_chapter=F.clone(created);with_chapter.marks.chapters[1]={chapterUid=2,title='Selected chapter'}
local last=C.make(codec,with_chapter,'delete',with_chapter.marks.updated[2])
expect(C.check(snapshot,last.metadata),'last-mark descriptor removal not confirmed')
local remaining=F.clone(with_chapter);remaining.marks.updated[1].chapterUid=2
local remaining_plan=C.make(codec,remaining,'delete',remaining.marks.updated[2])
local after_remaining=F.clone(remaining);table.remove(after_remaining.marks.updated,2);after_remaining.marks.chapters=codec:json_decode('[]')
expect(not C.check(after_remaining,remaining_plan.metadata),'descriptor removal hid a remaining chapter mark')
local changed_title=F.clone(snapshot);changed_title.marks.chapters[1]={chapterUid=2,title='Changed selected title'}
expect(not C.check(changed_title,last.metadata),'changed selected title accepted as removal')
altered=F.clone(created);altered.thoughts.reviews[1].chapterUid=2;altered.thoughts.reviews[1].range=ref.range
expect(not pcall(C.make,codec,altered,'delete',altered.marks.updated[2]),'linked thought deletion allowed')
expect(not pcall(C.make,codec,created,'create',ref,{bookId='900001',version=77}),'overlapping selection allowed')
for _i,operation in ipairs({'create','delete','edit'}) do
    local body=F.clone(operation=='create' and plan.body or deletion.body);body.unexpected=true
    expect(not C.validate_body(operation,body),'extra write field allowed')
end
local Auth=require('weread.lib.native_authorization');local calls,claimed=0,false
codec.request=function(_self,options)
    calls=calls+1;expect(claimed and options.method=='POST' and options.url=='https://i.weread.qq.com/book/removeBookmark','path or claim escaped')
    expect(options.sensitive and options.skip_cookie and options.persist_response_cookies==false and not options.headers.Cookie,'private transport changed')
    return codec:json_encode({succ=1}),200
end
local auth=Auth:new(codec,{expected_vid='900000',is_current=function() return true end})
local credentials={vid='900000',accessToken='synthetic-access'}
expect(not pcall(auth.write_my_highlight,auth,credentials,'delete',deletion.body) and calls==0,'missing claim sent')
auth:write_my_highlight(credentials,'delete',deletion.body,function() claimed=true end)
expect(calls==1,'write replayed')
codec.request=function(_self,options)
    calls=calls+1;expect(claimed and options.url=='https://i.weread.qq.com/book/updateBookmark','style wrote to removal path')
    return codec:json_encode({succ=1}),200
end
auth:write_my_highlight(credentials,'style',styling.body,function() claimed=true end)
expect(calls==2,'style write replayed')
auth:write_my_highlight(credentials,'color',{bookmarkId='new',style=1,colorStyle=3},function() claimed=true end)
expect(calls==3,'color write replayed or used wrong path')
print('mark_edit_contract_spec: '..checks..' checks')
