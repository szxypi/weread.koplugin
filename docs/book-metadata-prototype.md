# 原生书籍详情与后台资料读取

## 界面与数据来源

书籍详情使用 KOReader 的标题栏、文字、滚动容器和按钮绘制；首页、书架和书城也采用原生控件。
正文交给 KOReader 的 EPUB 引擎排版。这里的 Web 指数据来源；插件不加载网页界面，也不执行网页 JavaScript。
简介中的 HTML 标签和实体转换为原生文字，保留段落以及 `2 < 3, 5 > 4` 等普通文本。

当前账号有墨水屏授权时，优先固定 GET `https://i.weread.qq.com/book/info?bookId=…`；
无原生授权时保留官方 Skill `/book/info` 优先、Web Reader GET 回退的路径。
原生 HTTP 401 先尝试最多一次续期；仍失败或遇到 403／50x、传输错误、超时时，按已捕获凭据回退 Skill／Web；
任一详情接口返回 429 时，结束本次刷新并保留已有详情、阅读位置和下载入口。原生接口的业务拒绝、异常响应或书籍身份不匹配也会结束刷新。账号资料授权缺失时，打开详情直接显示本机内容，主动刷新仍提供登录入口。
只有墨水屏授权、且本机尚无通过账号通道核对的详情时，普通数字书号在原生接口返回上述可回退错误后，还可向公开资料接口查询该书一次。公开请求不发送或保存登录凭据。返回资料核对书号后按当前账号保存，供离线打开。已核对的账号详情优先保留，导入书沿用原有详情通道。
Web Reader 只从 JSON 初始状态提取 `reader.bookInfo`。
Web Reader 明确返回 HTTP 401 时，当前详情请求最多续期一次；续期前绑定已保存凭据，完成后核对同账号及持久化回执，再只重读该书的 Web 资料，不重复原生或 Skill 查询。再次 401、限流、取消、切换账号／书籍或关闭页面时停止，保留已有资料和阅读状态；续期结果不明确时不重发授权请求。普通 403、429、响应超限及传输错误不会触发续期。
两种尺寸的打包插件在模拟服务中完成上述续期、连续过期和 429 检查，并验证资料仍在原生界面显示且本机阅读状态保留；整套书架、公众号和阅读回归也通过。[脱敏记录](validation-assets/2026-11-20/book-metadata-web-renewal.json)不包含真实账号请求；真实自然过期和实体设备仍待验收。
后台进程只传回书名、作者／译者、简介、出版社、ISBN、分类、出版时间、封面及可用的字数／评分字段。
响应上限 4 MiB，简介上限 64 KiB，后台返回管道上限 256 KiB。
实际读取通过 `Client` 的证书链和 SAN 域名校验，固定原站与书籍，错误内容不进入诊断。

打包插件在 600×800 和 1264×1680 模拟尺寸使用合成的墨水屏登录状态和原生 HTTP 503，从真实公开搜索结果打开书籍。每次恰好一次匿名详情请求，简介与回包逐字节一致。全新进程断网重开仍显示同一简介，零网络请求。此项没有使用真实账号授权；真实原生接口的故障响应和实体 Kindle 仍待验证。

这条资料读取不应用 ReaderState，不请求云端进度；原始页面中的位置、会话参数和书籍版本不进入资料投影。
在内存中捕获的登录凭据只用于此请求，不保存响应 Cookie。
后台及主进程均检查账号、Web／Skill 凭据和原生授权修订；清除或续期授权后旧结果不能提交。
关闭、取消或过期页面不会覆盖缓存或重新打开详情。
旧页面的刷新回调不会取消新的请求。

## 缓存与本机阅读状态

首次从书架进入缺少资料的书籍会后台获取资料；有缓存时直接显示，仍可点击“获取最新信息”手动刷新。
离线保留已有资料；失败显示缓存；加载提示支持取消，网络与页面解析不在 UI 事件循环运行。
加载途中断网，会立即显示当前书籍的本机资料。手动刷新途中断网时，原详情和简介滚动位置保留。

旧逻辑刷新详情时还读取云端进度并覆盖本机位置，本次已移除该行为。
现在完成请求后重新读取最新的本机书籍记录，仅合并经过白名单校验的展示字段。
读取期间发生的翻页、下载、待上传位置、文件路径、EPUB 版本等保留当前值，
资料缓存继续写入账号独立 SQLite 和原有 per-book 存储，不扩大全局设置中的集合数据。

刷新前和提交前都会核对本机记录的书籍身份。若提交前观察到记录被删除、编号发生冲突，或同一书号存在两份有歧义的数字／字符串索引，则停止保存并提示；不会根据本次回调重新创建已删除记录或覆盖另一条记录。可确认的旧数字索引保留阅读状态并归一为字符串索引。两种尺寸的合成原生环境在后台请求期间修改／移除实际本机记录，检查了 SQLite 不写入、数据保留及正常刷新；提交前核对与保存之间的跨进程竞争、真实账号异常并发和实体设备尚未验收。

## 只读原型和实际账号

`scripts/verify_book_metadata.py` 默认离线，不访问钥匙串或网络。
显式复用保存的会话后，先核对账号，再最多抽取 4 本现有书架书籍（默认 2 本）。
资料、书籍 ID 和凭据仅在内存中处理；报告只包含数量、字段名和固定状态。
服务端更新的已核对 Cookie 会先保存到用户授权的项目钥匙串，再执行可选对照。
凭证保留至整体目标验收收尾。

```sh
python3 scripts/verify_book_metadata.py
python3 scripts/verify_book_metadata.py --saved-session
# --lua-command 必须最后；路径对应本项目验证容器。
python3 scripts/verify_book_metadata.py --saved-session --native-http --lua-command \
  docker exec -i -e XDG_RUNTIME_DIR=/validation/source-binding-xdg \
  -w /validation/runtime/lib/koreader weread-validation xvfb-run -a \
  ./luajit /source/spec/koreader/book_metadata_probe.lua /source
```

[真实账号去敏结果](validation-assets/2026-11-09/book-metadata-owner-readonly.json)：
139 本书架中抽取 2 本，简介、出版信息、评分等可用字段的 Python、Lua 模型及原生 HTTPS 投影全部一致；
原生只发送 2 个固定 Reader GET，没有账号数据写入。
这 2 本的 Reader 数据没有返回字数；没有推导或虚构该字段。
Web Reader 资料属于回退入口；更多书籍类型、真实过期和实体 KO2 仍待验证。
后续已另完成五本 CB_ 编号书籍的原生／Web 协议及两尺寸文件缓存详情，范围与限制见[CB_ 详情说明](cb-book-metadata.md)。
性能专项测量安排在全部功能开发和测试完成之后，目前不声称已经测得真机性能提升。

## 加载期间的页面变化

后台加载书籍资料时，插件保留发起时的页面、账号、阅读文档与会话，并在应用结果前重新核对。用户切页、关闭页面或切换阅读会话后，迟到的资料不会保存或打开旧详情；原有缓存和当前页面保留。

加载期间到达的封面和阅读进度仍会保存，但会暂缓重建书架或首页。取消加载后显示最新结果；成功打开详情后，在返回父页面时刷新。新的加载和用户切页优先于旧的延迟刷新，不会把用户带回旧页面。

针对旧代码的组件测试复现了切页后仍打开旧详情；修复后覆盖页面替换／关闭、文档／会话和详情变化，以及刷新取消与新旧操作交错。600×800 和 KO2 尺寸的实际 KOReader 合成服务测试通过资料延迟、切页、正常打开、后台封面、取消及续期回归；实体 Kindle 仍待验收。

真实账号在两种模拟尺寸重新完成正常选书、原生阅读与新进程离线重开，云端位置不变、没有账号数据或授权写入，见[600×800 报告](validation-assets/2026-11-20/owner-metadata-scope-600.json)和 [KO2 尺寸报告](validation-assets/2026-11-20/owner-metadata-scope-ko2.json)。这两次验证没有模拟真实账号切页竞态；该竞态由前述合成服务测试覆盖。

离线读完标记同步完成后的重绘也等待资料加载；若弹窗先拦截了封面重绘、关闭后才开始加载资料，重绘执行时会再次检查加载状态。取消资料加载后刷新，打开详情后等返回书架时刷新。两种模拟尺寸的实际原生界面、合成离线队列和缩略图工作进程通过相关竞态与返回检查；真实账号 KO2 尺寸的正常阅读及离线重开回归通过，见[报告](validation-assets/2026-11-20/owner-finish-metadata-ko2.json)，该真实回归不含读完标记修改。

普通尺寸离线队列首次组合运行在新进程补传等待超时，竞态检查已通过；[首次记录](validation-assets/2026-11-20/finish-metadata-600-initial.json)保留。随后独立重跑完整流程通过，超时原因尚未确定，见[普通尺寸](validation-assets/2026-11-20/finish-metadata-600.json)与 [KO2 尺寸](validation-assets/2026-11-20/finish-metadata-ko2.json)的合成记录。

离线书架成员同步成功时，经过确认的书架快照也可能在资料读取期间更新。现在仅当请求在更新前仍属于当前账号、页面、书籍和阅读会话，且更新过程中这些上下文保持不变时，才接续新的快照；主动切页、切书或其他上下文变化仍会丢弃旧结果。详情关闭后返回更新后的书架；取消读取则显示已保存的快照。

该问题已在修复前的原生模拟复现。修复后，两种尺寸使用真实 KOReader 工作进程和合成服务，让延迟的资料请求与离线移书同步同时进行，核对详情打开、返回后的书架和单次发送；组件测试另覆盖页、文档、会话及其他上下文变化。真实账号在 KO2 模拟尺寸完成正常阅读和离线重开回归，云端位置未变、没有账号数据或授权写入，见[报告](validation-assets/2026-11-20/owner-membership-metadata-ko2.json)；该真实回归没有执行书架修改或并发竞态。

## 原生控件验收

打包插件在官方 KOReader v2026.07.1 ARM64／Ubuntu／Xvfb 的 600×800 和 KO2 尺寸 1264×1680／300 DPI 通过：

- 实际后台进程、管道、HTTP、SQLite、原生详情控件和简介文字绘制。
- 网络请求等待期间 UI 心跳继续执行；官方查询失败后一次 Web 回退；资料可离线重开。
- 请求中本机进度从 83 更新为 84 后，完成时保留 84；章号、待上传 83、原文件版本 47 保持不变。
- 403 保留缓存；关闭加载提示终止子进程；Cookie 变化或过期回调不提交资料。
- 全链路没有因详情刷新新增进度查询或写入；同时回归实际下载、单章／整书 EPUB 和阅读器。

截图为合成书籍：[600×800 原生详情](validation-assets/2026-11-09/book-metadata-600.png)、
[KO2 尺寸原生详情](validation-assets/2026-11-09/book-metadata-ko2.png)。

## 墨水屏资料接口

`scripts/verify_native_metadata.py` 参考 MiuRead `eink_client.lua` 的 `book()`，
复用用户授权保存的墨水屏钥匙串条目（见[授权生命周期](native-bookstore-prototype.md#本机开发授权)）。
默认离线；显式 `--saved-session` 才核对同账号并读取书架及最多 4 本选定书籍的资料，默认 2 本。
没有扫码、续期或账号写入；失败／取消不删除已授权保存的条目。

[原生接口真实去敏报告](validation-assets/2026-11-09/native-metadata-owner-readonly.json)：
2 本真实书籍的 Python／Lua 模型和 KOReader HTTPS 展示投影全部一致；
两者都返回简介、出版信息、字数、评分等字段，其中 1 本有译者。
原生仅发送 2 个固定 `/book/info` GET，没有读取或写入进度，也不导出书籍版本。
原生 `totalWords` 经与其他资料相同的有限数值校验后映射成展示字段 `wordCount`；不修改响应或保留原字段。
原生 `version`、`finishReading`、进度和会话信息均不进入资料缓存。

```sh
python3 scripts/verify_native_metadata.py
python3 scripts/verify_native_metadata.py --saved-session
python3 scripts/verify_native_metadata.py --saved-session --native-http --lua-command \
  docker exec -i -e XDG_RUNTIME_DIR=/validation/source-binding-xdg \
  -w /validation/runtime/lib/koreader weread-validation xvfb-run -a \
  ./luajit /source/spec/koreader/book_metadata_probe.lua /source
```

合成账号的完整运行检查覆盖原生无 Skill 密钥读取、UI 心跳、字数／简介／出版信息／评分、账号 SQLite、
加载期间本机进度更新、授权修订变化、取消／关闭、Skill／Web 回退和 429 缓存保护。
使用[600×800 原生接口截图](validation-assets/2026-11-09/native-eink-metadata-600.png)与
[KO2 尺寸截图](validation-assets/2026-11-09/native-eink-metadata-ko2.png)检查排版，截图不含真实账号内容。
原生资料读取在 HTTP 401 时复用已有续期流程最多恢复一次，成功后重新读取资料；再次 401 不再续期。
授权与普通凭据仍须匹配本次请求，取消／关书／休眠停止自有任务，回执不明保留待确认标记。
未确认的续期不由后续资料请求重放；既有手动／本地保存重试入口继续可用。
见[续期说明](eink-renewal-prototype.md#插件行为)。资料接口的真实失效／限流与实体 KO2 待验收；
另已在统计接口观察真实 HTTP 401，并完成一次续期及恢复组合，范围见[统计说明](native-statistics-prototype.md)。
