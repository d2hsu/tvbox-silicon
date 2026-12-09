# 歌单导入 + 网易云/QQ 账号歌单实施文档

> 内部工作文档，不随 PR 提交。目标 issue：#2317 / #3121 / #4792 / #1996 / #2392 / #4499。
> 合并为一个 PR：① 歌单链接导入（匿名）② 网易云/QQ 扫码登录与账号歌单。
> 参考实现：Coda（GPL-3.0，与映匣同许可证，可合法借鉴；协议细节以公共资料重新实现，注明出处）。

## 1. 范围

**做**：
- 粘贴网易云/QQ 歌单链接或分享文本 → 导入到「喜欢的专辑/歌单」（匿名，零登录）
- 网易云/QQ 扫码登录 → 首页展示账号歌单（创建+收藏+「我喜欢」）→ 打开复用现有歌单页
- 账号体系：凭据存 Keychain，设置页管理登录/退出

**不做**：
- 酷狗/汽水/波点（酷狗随后续 PR，汽水因 WKWebView 依赖且 tvOS 不可用而排除）
- 微信登录态的 QQ 账号兼容（只保证 QQ 扫码登录的主路径；拉不到时给提示）
- 写操作（收藏/取消、建删单、加歌）
- 专辑链接导入（解析器识别后给明确提示，fast-follow）
- 每日推荐、私人 FM、VIP 会员播放

## 2. 整体架构

```
┌─ UI ────────────────────────────────────────────────┐
│ MusicLikedCollectionsView 顶部「导入歌单」入口         │
│ MusicSettingsView「账号」区（网易云/QQ 两行）           │
│ MusicQRLoginSheet（扫码登录，两平台同构）               │
│ MusicHome「账号歌单 shelves」（登录了才出现）            │
└─────────────────────────────────────────────────────┘
┌─ App/TVCore 桥 ──────────────────────────────────────┐
│ MusicAccountStore（@Observable）登录状态、账号信息      │
└─────────────────────────────────────────────────────┘
┌─ TVCore ────────────────────────────────────────────┐
│ MusicPlaylistLinkParser / MusicPlaylistImporter      │
│ NeteaseQRLogin / QQMUSICQRLogin（轮询状态机）           │
│ NeteaseEAPI（AES-128-ECB 加密，~60 行）               │
│ QQMusicAuth（cookie 罐、uin/gtk 派生）                │
│ NeteaseMusicCatalog / QQMusicCatalog 扩展：           │
│   ├─ 请求挂登录 cookie                                │
│   └─ userPlaylists() -> [MusicCollection]            │
└─────────────────────────────────────────────────────┘
        凭据：SecretVault(Keychain) "music-accounts"
```

**关键复用**：账号歌单就是 `MusicCollection`（kind=.playlist），歌单页/队列/历史/收藏/助理工具全零改动。导入的歌单进入 `favorites.musicCollections` 后自动走 iCloud 同步——tvOS 上不能方便粘贴的答案就是「手机导入，电视同步出现」。

---

# 第一部分：歌单链接导入

## 3. 链接格式清单

### 网易云（ID 为纯数字）

| 形态 | 示例 |
|---|---|
| 桌面站 | `https://music.163.com/playlist?id=24381616` |
| 移动页 | `https://music.163.com/m/playlist?id=24381616` |
| 旧 hash 路由 | `https://music.163.com/#/playlist?id=24381616`（fragment 也要查） |
| 短链 | `https://163cn.tv/AbCdEf`（302 → 完整链接） |
| 分享文本 | `分享网易云音乐歌单《xx》 https://music.163.com/playlist?id=24381616&uct2=...` |

### QQ 音乐（disstid 为纯数字）

| 形态 | 示例 |
|---|---|
| 新 Web 站 | `https://y.qq.com/n/ryqq/playlist/1234567` |
| 移动分享页 | `https://i.y.qq.com/n2/m/share/details/taoge.html?id=1234567` |
| 短链 | `https://c6.y.qq.com/base/fcgi-bin/u?__=xxxxx`（302 链） |
| 分享文本 | 分享卡片复制的文本里嵌上述任一 URL |

### 解析规则

1. 从粘贴文本提取第一个 `https?://` URL（裁剪尾部标点），允许任意前后包裹文本
2. 按 host+path/query/fragment 匹配 → `(platform, playlistID)`
3. host 是已知短链域（`163cn.tv` / `c6.y.qq.com`）→ `.resolve(url)` 待重定向
4. 识别出网易云/QQ 但不是歌单（`/album`、`/song`、`/n/ryqq/albumDetail` 等）→ `unsupportedKind`
5. 其余 → `notALink`

## 4. 重定向解析

- `MusicHTTPResponse` 加可选字段 `url: URL?`（additive，默认 nil），`URLSessionMusicTransport` 填 `http.url`
- GET 短链（limit 1KB）→ final URL → 重新走解析；最多 3 跳

## 5. 导入元数据拉取

| 平台 | 端点（现有 `tracks(of:)` 同款） | 字段映射 |
|---|---|---|
| 网易云 | `GET /api/v6/playlist/detail?id=&n=1000` | `playlist.name/creator.nickname/coverImgUrl+"?param=300y300"/trackCount` |
| QQ | `POST musicu.fcg` `uniform_get_Dissinfo`（`song_num:1`，只要 dirinfo） | `req.data.dirinfo.dissname/nickname/logo/songnum` |

各加一个 `static func playlistDetail(_ json:) -> MusicCollection?` 纯解析。歌单不存在/私密 → `notFound`（文案「歌单不存在或未公开」）。

## 6. 导入 UI

- 入口：`MusicLikedCollectionsView` 顶部一行「导入歌单」（icon `square.and.arrow.down`），空态文案补充提示
- sheet 状态机：`input → resolving → success(歌单卡片可点进详情) ⇆ failure(错误+返回)`
- 成功：`favorites.add()` **insert-if-absent**（不能用现有 toggle——已存在会删掉），已收藏视为成功
- `Favorites` 新增 `add(_ collection:)` 方法

---

# 第二部分：账号体系

## 7. 数据模型与存储

```swift
struct MusicAccount {
    var platform: MusicPlatform        // .netease / .qq
    var userID: String                 // 网易云 uid / QQ uin
    var nickname: String
    var avatar: URL?
    var credentials: [String: String]  // cookie 键值（网易云）或完整 cookie 罐（QQ）
}
```

- 存储：`SecretVault(store: SecretStores.app, account: "music-platform-accounts")`——与网盘/漫画凭据同模式，Keychain，**不随 iCloud 同步**（与设置页「Accounts stay on each device」一致）
- `MusicAccountStore`（TVCore，`@Observable`/`ObservableObject` 单例）：
  - `account(for: platform)`、`signIn/save`、`signOut`
  - `credentialRevision` 版本号，歌单 shelf 据此刷新
  - 失效检测：拉账号歌单返回鉴权错误 → 标记 `expired`，UI 显示「重新登录」

## 8. 网易云扫码登录

### 加密层（`NeteaseEAPI`，~60 行）

eapi 协议（公共资料，NeteaseCloudMusicApi 等广泛记录）：
- AES-128-ECB + PKCS7，固定 key `e82ckenh8dichen8`
- 报文：`digest = md5("nobody\(path)use\(text)md5forencrypt")`，明文 `\(path)-36cd479b6b5-\(text)-36cd479b6b5-\(digest)`，加密后 hex 大写，POST 表单字段 `params`
- 请求打到 `https://interface.music.163.com/eapi<path>`（host 替换 + `/api` → `/eapi`）
- CommonCrypto 实现，参考 Coda `NeteaseCrypto.swift`（GPL-3.0 同许可证）

### 登录流程

```
1. POST /eapi/login/qrcode/unikey  {type: 3}        → unikey
2. 二维码内容 = "https://music.163.com/login?codekey=<unikey>"
   （本地 CoreImage 生成 QR 图——app 内已有 QR 生成代码可复用，
    参考 CloudDriveQRLogin 怎么画码）
3. 轮询 POST /eapi/login/qrcode/client/login {key, type: 3}，2~3 秒间隔：
   800 过期 / 801 等待扫码 / 802 已扫码（带 nickname，提示手机确认）/ 803 成功
4. 803 时从响应 Set-Cookie 收割 MUSIC_U 等（__csrf、NMTID 按需）
5. GET /eapi/user/account（带 cookie）拿 uid + nickname + avatar，存入账户
```

### 账号接口

- 用户歌单：`POST /eapi/user/playlist {uid, limit: 2000, offset: 0, includeVideo: false}`——一次返回创建+收藏，**首个固定是「我喜欢的音乐」**（歌名 heart 标记）
- 歌单详情/曲目：沿用现有 `/api/v6/playlist/detail` 明文端点，**挂 cookie**（私有歌单需要；公开歌单匿名也能拉）
- 续期（可选，便宜）：`/api/login/refresh` 每次启动 app 或打开音乐页时调一次

## 9. QQ 音乐扫码登录

### 登录流程（逆向自腾讯通行证公共协议，Coda 已验证）

```
0. GET xui.ptlogin2.qq.com/cgi-bin/xlogin?appid=716027609&daid=383&...
   → 种 pt_login_sig（轮询必须回显，否则确认会被判过期）
1. GET ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=<rand>&daid=383&pt_3rd_aid=100497308
   → body 就是二维码 PNG；从 Set-Cookie 拿 qrsig
2. 轮询 GET ptqrlogin?ptqrtoken=<hash33(qrsig)>&login_sig=<pt_login_sig>&u1=...&action=0-0-<ms>&...（3 秒间隔）
   应答是 ptuiCB 回调文本，解析第一个状态码：
   '66' 等待扫码 / '67' 已扫码待确认 / '65','68' 过期 / '0' 成功（带跳转 URL）
3. 成功：跟随跳转 URL 重定向链（graph.qq.com → check_sig，最多 6 跳，校验域名为 qq.com）
   沿路收割 Set-Cookie：skey / p_skey / qqmusic_key / p_uin / pt2gguin / uin 等
   —— 注意按域保留 cookie 的 domain/path 信息，graph.qq.com 和 y.qq.com 都会发 p_skey
4. uin 规范化：p_uin 形如 "o0123456789" → 去 'o' 前缀去前导零
   gtk = hash33(skey)（JS 经典算法：h=5381，逐字符 h = h*33 + c，取 31 位）
```

hash33 是纯整数运算，无加密库依赖。全程无加密，但**坑多**：cookie 罐要跨域收集、pt_login_sig 必须回显、跳转链要校验腾讯域防钓鱼。

### 账号接口（只做 QQ 扫码主路径，多层兜底按序尝试）

1. **创建的歌单**（优先官方接口）：
   ```
   POST musicu.fcg
   comm: {ct:24, cv:0, uin, g_tk, platform:"yqq"}
   req_1: {module: music.musichallSong.PlayListDataServer, method: GetUserPlaylist,
           param: {uin, sin:0, size:200, order:1}}   // 1=创建 2=收藏 3=我喜欢
   ```
2. 空则兜底旧接口 `GET c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostuin=<uin>&sin=0&size=200&g_tk=<gtk>&loginUin=<uin>&...`
3. 收藏的歌单兜底 `GET c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=<uin>&reqtype=3&sin=0&ein=80&g_tk=<gtk>`
4. **「我喜欢」**：固定伪歌单 id `-201`（封面 `y.gtimg.cn/mediastyle/global/img/cover_like.png`）——API 经常不返回它，本地无条件补在首位
   - 打开时曲目走 `order:3` 的 GetUserPlaylist 或 `uniform_get_Dissinfo`（实现时用真账号验证哪条通）
5. 微信登录态账号（cookie 里是 wxuin/wxopenid 而非 p_uin）：v1 不做专门兼容，拉到空列表时提示「部分微信登录的账号暂不支持」

### cookie 注入

QQ 的 catalog 请求（`musicu.fcg` 等）登录后挂 cookie 串：uin/qqmusic_key/p_skey 等拼 `a=b; c=d`。**只挂到 y.qq.com/qq.com 域**。
私有歌单的 `uniform_get_Dissinfo` 匿名会失败或返回不全，登录态下正常——打开账号歌单的曲目拉取挂 cookie 即可，公开歌单逻辑不变。

## 10. 扫码登录 UI（两平台同构）

```
MusicQRLoginSheet（仿 CloudDriveQRLogin 交互）
├─ 二维码图（网易云本地生成 / QQ 用接口返回的 PNG）
├─ 状态文案：正在获取 / 请用 xx App 扫码 / 已扫码，请在手机上确认 / 已过期（刷新按钮）/ 成功
└─ 取消按钮
```

- 抽象 `MusicQRLoginFlow` 协议：`start() -> QRImage`、`poll() -> QRState`（waiting/scanned(name)/expired/success/failure），两个平台各一实现，sheet 复用
- 轮询在 sheet 消失时取消；iOS 前后台切换借鉴 Coda `QRLoginLifecycle`：退到后台暂停轮询，回前台用**同一个码**继续（不重新生成，用户可能已截图）；确认后的保存动作必须在前台完成、失败重试
- tvOS：扫码是最自然的方式（手机扫电视），全屏页
- iOS 单设备路径：文案提示「截图后在网易云/QQ App 扫一扫中选择相册识别」

## 11. 首页账号歌单 shelf

```
音乐首页（现有区块之后、browse shelves 之前）
├─ 网易云音乐 ›              ← 每个已登录平台一个 shelf
│   └─ [我喜欢的音乐] [歌单A] [歌单B] …   横排卡片
├─ QQ 音乐 ›
│   └─ [我喜欢] [创建…] [收藏…]
└─ 榜单/推荐/新碟（现有）
```

- 未登录平台不显示（**不做引导卡**——广告性质，jo32 不会喜欢；登录入口在设置里足够）
- 「我喜欢」固定首位：网易云就是列表第一个；QQ 本地补 `-201` 伪歌单
- 创建/收藏混排，卡片副标题用创建者名（自己的歌单显示「创建」或不标）
- 数据：`MusicAccountLibrary` 按平台缓存 `[MusicCollection]`，打开首页时刷新，失败静默保留旧数据；过期 → shelf 替换为一行「重新登录」按钮
- shelf 复用 `MusicBrowseShelves` 的卡片样式，但**不参与 `MusicBrowse.merge`**（账号内容独立排版）

## 12. 代码清单

```
Sources/TVCore/
├─ MusicPlaylistImport.swift     新：解析器 + 导入器
├─ MusicAccounts.swift           新：MusicAccount/MusicAccountStore/SecretVault
├─ MusicQRLogin.swift            新：MusicQRLoginFlow 协议 + 状态
├─ NeteaseEAPI.swift             新：eapi 加密
├─ NeteaseQRLogin.swift          新：网易云扫码 + userPlaylists
├─ QQMusicAuth.swift             新：cookie 罐/hash33/gtk/uin/扫码流程
├─ QQMusicAccount.swift          新：QQ userPlaylists（多层兜底）
├─ MusicNeteaseCollections.swift 扩：playlistDetail 解析 + cookie 注入
├─ MusicCollectionCatalogs.swift 扩：playlistDetail 解析 + cookie 注入
├─ MusicNetwork.swift            扩：MusicHTTPResponse.url
└─ Favorites.swift               扩：add(_ collection:)

App/
├─ MusicImportPlaylist.swift     新：导入 sheet（三端）
├─ MusicQRLoginSheet.swift       新：扫码 sheet（三端）
├─ MusicAccountViews.swift       新：设置账号区 + 首页 shelf
├─ MusicView.swift               扩：首页挂 shelf、LikedCollectionsView 加入口
└─ MusicPlayerViews.swift        扩：MusicSettingsView 加账号区

Tests/TVCoreTests/
├─ MusicPlaylistImportTests.swift
├─ NeteaseEAPITests.swift         （已知答案测试：固定输入比对加密输出）
├─ NeteaseAccountTests.swift      （userPlaylists 解析、803 cookie 收割）
└─ QQMusicAuthTests.swift         （hash33/gtk 已知答案、ptuiCB 解析、uin 规范化、歌单兜底链）
```

## 13. 测试计划

1. **解析器**：第 3 节表格全形态 + 干扰文本 + 短链 + 非歌单链接 + 垃圾输入
2. **eapi 加密**：固定 payload → 比对输出 hex（自实现后生成快照，防回归）；ECB/CBC 模式分支
3. **hash33/gtk/uin**：Coda 同款算法的已知输入输出对（`hash33("")`、典型 skey）
4. **ptuiCB 解析**：各状态码文本 → 状态枚举；畸形应答 → error
5. **userPlaylists 解析**：两平台罐头 JSON（创建/收藏/我喜欢标记）
6. **导入流程**：fake transport 全链路（含短链跳转）
7. **cookie 注入**：登录后 catalog 请求带 cookie、未登录不带、只挂匹配域
8. **favorites.add**：头部插入、去重

## 14. 本地化

5 语言（en/zh-Hans/zh-Hant/ja/ko），约 25 个 key：导入相关 10 个 + 扫码登录状态 8 个 + 账号区 5 个 + 错误文案 4 个（含「微信登录账号暂不支持」「登录已过期，请重新登录」）。

## 15. 实施顺序

1. `MusicHTTPResponse.url` + transport
2. 链接解析器 + 测试 → detail 解析 + 导入器 + `Favorites.add` + 测试 → 导入 UI
   （**这一段本身是独立可演示的，先跑通**）
3. `NeteaseEAPI` + 已知答案测试
4. 网易云扫码 + userPlaylists + `MusicAccountStore`/`SecretVault` 落库
5. QQ hash33/gtk + 扫码流程 + userPlaylists 兜底链
6. 设置账号区 + 扫码 sheet（两平台复用）
7. 首页 shelf + cookie 注入
8. 本地化 ×5
9. `swift test --filter` 窄测 → `Scripts/verify.sh` 全量 → 真机实测：
   - 两台官方 App 真实分享链接导入
   - 真实网易云/QQ 账号扫码、歌单拉取、播放一首歌

## 16. 风险

| 风险 | 等级 | 对策 |
|---|---|---|
| QQ 登录流程环节多（xlogin→ptqrshow→ptqrlogin→跳转链），一步出错全盘失败 | 高 | 逐环日志（Diagnostics，不含凭据）；实现时用真实账号逐环验证 |
| QQ 私有歌单/「我喜欢」曲目接口不明确 | 中 | 实现时真账号试 `order:3` 与 `uniform_get_Dissinfo` 哪条通，写死结论 |
| 网易云 eapi 被风控（低频只读，概率低） | 低 | UA 与官方 web 一致 |
| PR 太大 jo32 难审 | 中 | 两个功能共用 MusicCollection 基础设施、测试完备；PR 描述分节讲清；必要时按他的反馈拆 |
| 微信登录 QQ 账号歌单拉空 | 低 | 明确提示，不做兼容 |

## 17. PR 描述要点

- 引用 #2317 #3121 #4792 #1996 #2392 #4499
- 结构：Import by link（匿名）/ Sign in & account playlists（网易云、QQ）
- 强调：零新依赖、播放链路零改动、凭据只进 Keychain 不同步不日志、五语言、测试覆盖
- tvOS：扫码登录天然适配；链接导入靠 iCloud 同步 favorites
