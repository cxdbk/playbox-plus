# PlayBox+ 反馈中转(免费)

App 里的反馈(类别 Bug/功能建议 + 文字 + 一张图片 + 可选脱敏日志)
先发到这个 Cloudflare Worker,再由它转发到 Telegram 机器人。

**机器人钥匙只存在 Cloudflare 的密钥变量里**:不在 App 里、
不在仓库里、加密内置也不行(App 运行时要自己解密,逆向跟着
运行一遍就能拿走)。别人逆向 App 只能看到中转的公开地址;
中转按 IP 限流(每分钟 5 条)+ 全局限流(每分钟 60 条),
只收文字/图片/日志文件,有大小上限和蜜罐字段,刷不动机器人。

## 部署(一次性,免费,不绑卡)

前置:一个 Cloudflare 免费账号;本机装 Node.js。

```bash
cd server/feedback-relay
npm install            # 装 wrangler(开发依赖)
npx wrangler login     # 浏览器里登录 Cloudflare 授权
npx wrangler deploy    # 部署,得到 https://playbox-feedback.<你的子域>.workers.dev
```

## 填新钥匙(只填在 Cloudflare,不进聊天/仓库)

先在 Telegram 的 BotFather 里把旧机器人钥匙重置一把新的
(旧的已经在聊天里出现过,作废),然后:

```bash
npx wrangler secret put TG_BOT_TOKEN   # 粘贴新钥匙,回车;不回显、不落文件
npx wrangler secret put TG_CHAT_ID     # 填接收反馈的 Chat ID
```

先在 Telegram 里给机器人发一句话,它才能给你发消息。

## 把地址预置进 App

部署得到的地址加 `/feedback`,填进
`App/Views/FeedbackView.swift` 的
`FeedbackRelay.presetURLString`,重新编译发包后所有人开箱即用,
不用填任何东西。预置前也可以在 App 反馈页「免费中转」里
手动填地址测试。

## 验证

```bash
curl https://playbox-feedback.<你的子域>.workers.dev/health
# {"ok":true}
npm test   # 本地测试,Telegram 上游是打桩的,不真发
```

然后在 App 里发一条带类别、图片、勾选日志的反馈,
Telegram 应收到:标了【Bug】/【功能建议】的消息、图片、
以及 `playbox-log.txt` 日志文件(已脱敏,中转转发前再脱敏一遍)。

## 接口

`POST /feedback`,multipart 表单:

| 字段 | 说明 |
|---|---|
| `category` | `bug` 或 `feature`,转发时开头标【Bug】/【功能建议】 |
| `text` | 反馈文字,≤8000 字 |
| `photo` | 可选图片 jpeg/png/webp,≤5MB(按文件头校验) |
| `log` | 可选日志文本文件,≤1MB,转发为 Telegram 文档 |
| `website` | 蜜罐,App 永不填,填了直接拒绝 |

返回 JSON `{"ok":true}` 或 `{"ok":false,"error":"..."}`;
错误信息不含钥匙和上游细节。
