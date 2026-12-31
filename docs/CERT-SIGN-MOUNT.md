# 证书签挂载：suffix-mismatch 的确切解法

症状：证书签（lssign / 全能签 / Feather 等）装完，点「挂载文件夹」
进文件夹点「打开」没反应；日志 `mount picker cancelled
openSeconds=11`，`signing diag[...]` 行
`verdict=suffix-mismatch`，例如 bundle=`com.blmay.playboxplus`、
appID=`<team>.com.<随机>.<随机>`。原因是签名软件给的
application-identifier 后缀不等于 bundle id，系统不发原地
（asCopy=false）文件夹授权，选择器按取消返回。App 内改不了
签名，只能重签时把身份对齐。选签名软件的「修复文件导入」
真机点挂载闪退，**不要选它**。

## 解法二选一（重签重装后再挂载）

1. **改 bundle id**：在签名软件里把 bundle id 改成 app-id
   后缀（app-id 第一个点后面的全部，例如 appID=
   `ABCDE12345.com.XyZ123.aBcD` 就改成 `com.XyZ123.aBcD`；
   App 内兜底弹窗的判别话会直接算出这个值）再签。
   代价：改 bundle id 等于一个新 App，旧数据/下载不跟随，
   要留的先备份。
2. **导入 entitlements 文件**（不改 bundle id）：
   在签名软件里导入 `Packaging/PlayBoxPlus-cert.entitlements`，
   并选「开启文件访问」、不要选「修复文件导入」。文件内容只有
   身份两键，Xcode 变量形式（Xcode 模板与支持变量展开的
   签名工具的常见格式）：

   - `application-identifier` =
     `$(AppIdentifierPrefix)com.blmay.playboxplus`
     （展开为 `<team>.com.blmay.playboxplus`，后缀=bundle id）
   - `com.apple.developer.team-identifier` =
     `$(TeamIdentifierPrefix)`（展开为 team id）

   注意：不展开 Xcode 变量的签名工具会把字面量 `$(...)`
   嵌进签名，身份反而坏掉。装完先看日志 `signing diag`
   行：appID 里出现字面量 `$(AppIdentifierPrefix)` 就说明
   没展开——把文件里 `$(AppIdentifierPrefix)` 手改成
   `<你的 team id>.`、`$(TeamIdentifierPrefix)` 改成你的
   team id，再重签。

## 验证判据

重装后先看启动日志 `signing diag[launch]`：`verdict=ok`
（app-id 后缀 == bundle id）再挂载，picker 应回调 picked。
仍是 `suffix-mismatch` 说明签名软件没按所选方式改写身份，
改走解法 1。挂载被拒时 App 内兜底（选视频原地挂载 /
拷贝整个文件夹）照常可用，拷贝占空间、不是挂载。

背景与巨魔身份原理见 `docs/MOUNT-ENTITLEMENTS-20261230.md`；
`Packaging/PlayBoxPlus.entitlements` 是 CI 给巨魔的 ldid
假签名文件，不要拿它给证书签导入（假前缀 PLAYBOX001 与
证书 team 不符）。
