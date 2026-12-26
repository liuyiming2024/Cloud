# Cloud Drive

浏览器里的加密网盘。文件在你按下上传之前就已经是密文，
之后它只是在两个仓库之间被搬了一趟——搬它的那一方，你这边也看不到。

**在线地址**：<https://liuyiming2024.github.io/Cloud/>

## 怎么用

1. 打开上面的地址，用统一账号登录（<https://liuyiming2024.github.io/login.html>）
2. 没登录就复制好恢复码（登录后自动用账号派生钥匙，不用记）
3. 选文件，点「上传」
4. 下载用同一把钥匙；没登录时同一台浏览器会自动认

## 三个必须知道的限制

- **口令忘了就是忘了。** 没有找回、没有重置、没有客服。口令不上传、不存储，
  只在你这台浏览器里参与一次运算。
- **GitHub 不是网盘。** 单文件上限 100MB，总量上限 1GB（按人算），超过会先在本机拦下。
- **上传下载都要等几十秒**（直连通道）。文件由 GitHub Actions 搬运一趟，
  不是直传，为的是换取「存储侧的高权限凭据永不出现在浏览器里」；
  接上后端后由 Worker 直接读写，不再等 Actions。

## 没登录时怎么用

不登录也能用，但钥匙由**这台浏览器随机生成**，不上传、不进代码、站长也打不开。
页面上给一串「恢复码」（空间 id + 钥匙），复制存好；换设备或清了浏览器数据后
粘回来，空间和文件才能找回。没存码又清了数据，文件就找不回来。

**半个月（15 天）没有任何访问，这个匿名空间里的文件会自动清掉。**
列目录、上传、下载、删除都算一次访问；清理是顺带做的，不另起定时任务。
清掉的只是 `anon-` 空间，登录账号的文件不受影响。两条写入通道（Worker 与
Actions）用同一个存活期常量，回归测试会钉住它。

## 它不做什么

- 不引任何第三方库、不用 CDN、不用外部字体或图标包。整个页面由
  `index.html` + `css/style.css` + `css/fx-plus.css` + 10 个 `js/*.js`
  组成，全部同源静态文件（文件清单以 `index.html` 的引用为准）。
- 不在浏览器里保存你的口令。
- 不做在线预览、不做分享链接。文件按统一账号的归属 id 分开放，各自只能看自己那一份。

## 加密方式

AES-GCM 256 位，口令经 PBKDF2-SHA256（25 万次迭代）派生密钥。
文件分块加密，每块独立的随机 nonce，并把块序号放进 GCM 的附加校验数据——
缺块、重排、截断都会在解密时直接报错，不会静默给你半个文件。


## API

站外只有一个只读的静态清单：

```
https://liuyiming2024.github.io/Cloud/api/manifest.json
```

GitHub Pages 是纯静态托管，没有服务端可以代理读写请求，
因此**不存在任何站外可调用的写入接口**。

页面内有一套编程接口 `Cloud.api`，供同源的其他页面或控制台脚本使用。
它能做的事与界面上的按钮完全相同，不会更多——它拿不到私有存储库的地址，
也拿不到那枚高权限令牌：

```js
await Cloud.api.init();
const files = await Cloud.api.list();
const id = await Cloud.api.upload(file);
const blob = await Cloud.api.download(id);
const off = Cloud.api.on('change', () => Cloud.api.list());
```

清单里的 `pageApi` 一节是完整方法表。改动接口后跑一次
`node scripts/check-api.js .` —— 它会核对清单里声明的路径和方法是否真的存在，
防止清单说谎。

## 许可

保留所有权利。这是一个个人项目，不提供复刻与二次部署指南。

## fx-plus 是集群权威源

`css/fx-plus.css` 与 `js/fx-plus.js` 是视觉效果层的**权威源**：
主页 `liuyiming2024.github.io`（内联生成 + `--check-upstream`）、
`Chat`（`assets/`）、`Code`（`css/` + `js/`）都从这两份复制。

改这里之后，主页 / Chat / Code 的 CI 都会红，按提示把副本同步过去即可；
不要反过来改副本 —— 那样只会让四份越差越远。

## 密钥归谁：后端代持，访客只传用户密钥

站长 2026-12-23 明确：**仓库密钥一直用站长侧那枚，对面只需要登录，
传一个账号体系内的用户密钥，不需要（也不应该拿到）仓库 PAT。**

对应到代码：

- 页面只带 `X-Access-Token`：即统一账号会话 `wxlg_sb_token`，
  由主站 `SiteIdentity` 签发，同源共享（`js/auth.js` 只做适配，不另起炉灶）。
- `worker/drive.js` 用 Supabase `whoami()` 验出 uid / role，再用 `DRIVE_PAT`
  读写私有存储库 `Cloud_file`；配额、归属、站长判定全在服务端。
- `Cloud` 仓库的 `DRIVE_PAT` / `DRIVE_REPO` Secrets 已在，
  `drive.yml` 的搬运链路实测可跑通；浏览器从头到尾看不到它们。

**当前状态**：`worker/drive.js` 与 `worker/部署.md` 齐备，但 Worker 还没有
真实地址，所以 `js/config.js` 的 `worker` 暂为空。按部署文档建好 Worker、
配 4 个 Secrets 后，把地址填进 `worker`（或在页面控制台写
`localStorage.setItem('cloud_drive_worker', 'https://你的自定义域名')`），
令牌框即自动收起，游客登录就能用。

这是**部署动作**，不是代码缺陷；代码侧的「用户密钥 → 后端 → 我的密钥」链路已接好。
旧文档里「刻意未启用、不改」的终态已撤销，见 `Tool/threads/决策记录.md` 第 2 条。
