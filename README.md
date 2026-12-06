# Discourse Apple App 登录插件

这个插件给 **iOS App 内原生 Sign in with Apple** 提供三个接口：App 用系统 Apple 账号拿到
`identityToken`，插件用 Apple 公开的 JWKS 本地验签，按 `sub` 找到**已经绑定 Apple** 的论坛用户，
再签发一把用户 API Key。

它**不提供网页登录按钮，也不创建论坛账号**：

- 网页 Apple 登录 / 注册 / 绑定已有账号：由 Discourse 内置的
  [`discourse-apple-auth`](https://github.com/discourse/discourse-apple-auth) 负责；
- 手机号绑定 / 发帖前实名要求：由 [`discourse-sms`](https://cnb.cool/xuxiaowei.com.cn/discourse-sms) 负责；
- 本插件只负责「App 内一键登录 + 签发 api_key」，只对已绑定 Apple 的用户生效。

这样拆的原因：网页 Apple 登录要持有 Apple 的 `.p8` 私钥（Services ID + Team ID + Key ID + PEM），
而原生登录只需要 Apple 公开的 JWKS，**不需要 client_secret**。同一个论坛可以服务多个 App
（生产 / 开发），只要把 Bundle ID 加进 aud 白名单。

## 与「论坛坞」App 的配合

```mermaid
sequenceDiagram
  autonumber
  participant U as 用户
  participant App as 论坛坞 iOS App
  participant D as Discourse 论坛
  participant P as discourse-apple-app-login
  participant A as Apple

  U->>App: 点「通过 Apple 登录」
  App->>D: GET /apple-app-login/status
  D-->>App: enabled / native / web
  App->>D: POST /apple-app-login/challenge
  D-->>App: nonce（64 位 hex，5 分钟）
  App->>App: 生成 RSA 密钥对，sha256(nonce)
  App->>A: ASAuthorizationController（request.nonce = sha256(nonce)）
  A-->>App: identityToken（JWT）
  App->>D: POST /apple-app-login/user-api-key<br/>id_token / nonce / public_key / scopes / client_id
  D->>D: Apple JWKS 验签 + 校验 aud / nonce / exp / iat
  D->>D: 按 provider_name="apple" + sub 找论坛用户
  D-->>App: { payload: base64(RSA 加密的 api_key) }
  App->>App: 本地私钥解密、校验 nonce
  App->>D: GET /session/current.json（确认身份）
  App->>App: 写账号表、设为默认账号
  Note over App,D: 如果 current_user.sms_phone_binding_required=true<br/>App 再走 discourse-sms 的手机号绑定
```

未绑定时返回 `not_linked`，App 引导用户先在论坛完成注册 / 绑定：

- 新用户：打开论坛的 `/user-api-key/new` 或 `/signup`，用网页「通过 Apple 登录」注册；
- 老用户：登录论坛后访问 `/auth/apple`，或在「偏好设置 → 关联账号」里点 Apple。

绑定关系写入 Discourse 的 `user_associated_accounts`：

| 字段 | 值 |
|--|--|
| `provider_name` | `"apple"` |
| `provider_uid` | `identityToken` 的 `sub` |

**为什么网页注册的账号，原生登录能直接找到**：Apple 的 `sub` 与私有中继邮箱是 **Team 级**的，
同一个 Apple Developer Team 下的原生 App（Bundle ID）与网页 Services ID 拿到的是同一个 `sub`。
所以官方 `discourse-apple-auth` 写入的 `provider_uid` 与本插件查的是同一个值。

> 不要把网页登录用的 Services ID（例如 `io.xuxiaowei.www.web`）加进 `apple_app_login_native_client_ids`：
> 原生 identityToken 的 `aud` 是 App 的 **Bundle ID**，不是 Services ID。

## 安装

把本仓库放进 Discourse 的 `plugins/`，然后重建 / 重启：

```sh
cd /var/www/discourse/plugins
git clone https://cnb.cool/xuxiaowei.com.cn/discourse-apple-app-login.git discourse-apple-app-login
cd /var/www/discourse
bin/rails db:migrate   # 本插件没有迁移，跑一次是常规步骤
```

本插件没有前端资源，不需要额外 `assets:precompile`。重启后到
**管理 → 插件 → Apple App 登录** 打开设置。

## 设置

| 设置 | 默认 | 说明 |
|--|--|--|
| `apple_app_login_enabled` | false | 插件总开关；关闭时 `status.enabled=false`，App 隐藏入口 |
| `apple_app_login_native_enabled` | false | 原生登录开关；关闭时 `challenge` / `user-api-key` 返回 404 |
| `apple_app_login_native_client_ids` | 空 | 允许的 identityToken `aud`，列表设置，一条一个 iOS Bundle ID：生产 `io.xuxiaowei.www`、开发 `io.xuxiaowei.www.dev` |

`status` 返回：

```json
{
  "plugin": "discourse-apple-app-login",
  "version": "0.1.0",
  "enabled": true,
  "native": true,
  "bound_only": true,
  "web": true
}
```

- `enabled`：总开关；
- `native`：总开关 + 原生开关 + aud 白名单都就绪；
- `web`：Discourse 内置的 `discourse-apple-auth` 是否开启（供 App 在 `not_linked` 时决定是否引导去网页）；
- `bound_only`：固定 `true`，表示只对已绑定用户签发。

## 接口

### `GET /apple-app-login/status`

匿名可访问，始终 200（除非没装插件）。App 只认
`plugin=discourse-apple-app-login` + `enabled=true` + `native=true` 才显示入口。

### `POST /apple-app-login/challenge`

匿名；每 IP 每分钟最多 30 次。

```json
{ "nonce": "64 位小写十六进制", "expires_in": 300 }
```

### `POST /apple-app-login/user-api-key`

`application/x-www-form-urlencoded`，字段：

| 字段 | 必填 | 说明 |
|--|--|--|
| `id_token` | 是 | `ASAuthorizationAppleIDCredential.identityToken` 的 UTF-8 JWT |
| `nonce` | 是 | challenge 返回的原始 nonce（64 位 hex），一次性 |
| `public_key` | 是 | App 本次生成的 RSA 公钥 PEM，≥ 2048 位 |
| `padding` | 否 | `oaep` 时用 OAEP，否则 PKCS#1 v1.5 |
| `scopes` | 是 | 逗号分隔，必须在站点 `allow_user_api_key_scopes` 白名单内 |
| `client_id` | 是 | App 安装级的 `UserApiKeyClient` ID（**不是** Apple 的 client_id） |
| `application_name` | 否 | 显示在论坛「安全设置 → 授权应用」，默认「论坛坞」 |
| `push_url` | 否 | 推送地址；不传时签出的 key 没有推送 |

成功：

```json
{ "payload": "base64(RSA-OAEP({key, nonce, push, api}))" }
```

失败统一 `{ "error": "apple_app_login.…" }`，HTTP 4xx/5xx：

| error | HTTP | 含义 |
|--|--|--|
| `apple_app_login.disabled` | 404 | 总开关 / 原生开关关闭，或 aud 白名单为空 |
| `apple_app_login.rate_limited` | 429 | challenge / create / 同一 sub 太频繁 |
| `apple_app_login.nonce_mismatch` | 422 | nonce 不存在、过期、已被消费，或 token 的 nonce 对不上 |
| `apple_app_login.invalid_token` | 401 | JWT 结构 / 签名 / iss / aud / exp / iat / sub 校验失败 |
| `apple_app_login.token_replayed` | 409 | 同一个 identityToken 已经用过 |
| `apple_app_login.not_linked` | 409 | 该 Apple sub 还没绑定论坛账号 |
| `apple_app_login.suspended` | 403 | 论坛账号被停用 |
| `apple_app_login.pending_approval` | 403 | 待管理员审核 |
| `apple_app_login.second_factor_required` | 403 | 账号启用了两步验证，原生登录不绕过 |
| `apple_app_login.scopes_missing` / `scopes_not_allowed` | 422 | scope 缺失或不在站点白名单 |
| `apple_app_login.public_key_invalid` | 422 | 公钥不是 RSA 或小于 2048 位 |
| `apple_app_login.client_id_invalid` | 422 | `client_id` 为空或过长 |
| `apple_app_login.internal` | 500 | 兜底，日志有 `[apple-app-login]` 前缀 |

## nonce 的编码（最容易踩的坑）

App **不能**把 challenge 返回的原始 nonce 直接塞给 Apple：

1. 插件 `POST /challenge` 返回 `nonce`（64 位小写 hex）；
2. App 计算 `SHA-256(nonce)`，得到 **小写十六进制字符串**；
3. `ASAuthorizationAppleIDRequest.nonce = sha256Hex`；
4. Apple 把这个值**原样**写进 identityToken 的 `nonce` claim；
5. 插件拿到原始 `nonce`，再算一次 `Digest::SHA256.hexdigest(nonce)`，与 claim 比对。

直接比较原始 nonce、或把原始 nonce 交给 Apple，都会得到 `nonce_mismatch`。

## 安全口径

- 只信验签后的 `sub`；不接受客户端上报的 `sub` / `email` / `username`。
- nonce 一次性消费；identityToken 按 SHA-256 哈希做 10 分钟重放缓存。
- `aud` 只放 iOS Bundle ID；网页 Services ID 不放进原生白名单。
- JWKS 缓存 1 天；未知 `kid` 强制刷新一次后仍失败则拒绝。
- 只允许 `RS256`；拒绝 `alg: none` 和其他算法。
- `iat` 必须在 5 分钟内，`exp` 必须未过期，允许 60 秒时钟偏差。
- 2FA 用户直接拒绝；待审核 / 停用按状态返回。
- 不记录 identityToken、authorizationCode、client_secret、邮箱；只记录错误原因。
- 公钥只接受 RSA ≥ 2048 位；scope 走 `UserApiKey.allowed_scopes` 白名单。
- 每次签发先删该用户在该 `client_id` 下的旧 key，论坛「授权应用」里不会堆积。

## Apple Developer / Xcode 配置

原生登录只要求 App ID 打开 **Sign in with Apple**：

1. Apple Developer → Certificates, Identifiers & Profiles → Identifiers：
   - 生产 App ID `io.xuxiaowei.www` → 勾选 **Sign in with Apple**；
   - 开发 App ID `io.xuxiaowei.www.dev` → 同样勾选。
2. Xcode 工程的 Debug / Release 都要有 `com.apple.developer.applesignin = ["Default"]` 的
   entitlements；Release 的 Provisioning Profile 要重新生成，确保包含这个 capability。
3. 把两个 Bundle ID 填进 `apple_app_login_native_client_ids`。

网页 Apple 登录（注册用）是另一套配置，由 `discourse-apple-auth` 负责：

| 设置 | 示例 |
|--|--|
| `sign_in_with_apple_enabled` | true |
| `apple_client_id` | `io.xuxiaowei.www.web`（Services ID，不是 Bundle ID） |
| `apple_team_id` | `JDYZXW466H` |
| `apple_key_id` | Apple 后台生成的 Sign in with Apple Key ID |
| `apple_pem` | `.p8` 私钥内容 |

## 与手机号绑定（discourse-sms）的关系

本插件只签发 api_key，**不处理手机号**。论坛开启
`sms_require_phone_binding` / `sms_force_phone_binding_redirect` 后：

- App 登录成功后读 `/session/current.json` 的 `sms_phone_verified` /
  `sms_phone_masked` / `sms_phone_binding_required`；
- 未绑定时 App 用当前账号的 `User-Api-Key` 调 `discourse-sms` 的
  `/sms/send_code` + `/sms/verify_code` 完成绑定；
- 新用户仍然通过网页 Apple 登录注册，注册后由 App 补绑手机号；本插件不做自动注册，
  也不使用合成邮箱。

> 不要用「手机号 + 假邮箱」自动建号：论坛的邀请制、审核、条款、实名验证都会被绕过，
> 而且 `discourse-sms` 已经提供了 `sms_require_phone_on_signup` 与一次性注册 token。

## 测试矩阵

| 维度 | 用例 |
|--|--|
| Token | 有效 / 过期 / 错误签名 / 错误 iss / 错误 aud / 错误 nonce / 缺 sub / 未知 kid |
| 重放 | 同一 identityToken 第二次请求 → `token_replayed` |
| 绑定 | 已绑定 → 成功；未绑定 → `not_linked`；网页 Apple 注册的账号 → 原生能登录 |
| 账号状态 | 正常 / 待审核 / 停用 / 2FA / 禁言（可登录） |
| 设置 | 插件关闭 / 原生关闭 / aud 为空 → App 隐藏入口 |
| 构建 | 生产 / 开发 Bundle ID 都能通过 aud 校验；Release profile 含 Sign in with Apple |
| 跨端 | 网页 Apple 登录与 iOS 原生登录落到同一个论坛用户（`sub` 相同） |

## 排查

| 现象 | 先看什么 |
|--|--|
| App 不显示 Apple 入口 | `GET /apple-app-login/status` 是否 200、`plugin` 是否本插件、`enabled` / `native` 是否 true、aud 是否填了当前 Bundle ID |
| `invalid_token` | 看日志里的 `aud=...`；确认 App 的 Bundle ID 在 `apple_app_login_native_client_ids`，identityToken 未过期，JWKS 可访问 |
| `nonce_mismatch` | challenge 是否 5 分钟内；是否已被消费；App 是否把 **SHA-256 hex** 放进 `request.nonce` |
| `token_replayed` | App 不要复用同一个 identityToken；重新走 challenge + Apple 授权 |
| `not_linked` | 该 Apple sub 还没绑定论坛账号；先走网页 `/auth/apple` 或「偏好设置 → 关联账号」绑定 |
| `second_factor_required` | 该论坛账号开了两步验证；按产品规则改用网页登录 |
| `public_key_invalid` | App 传的是 RSA 公钥 PEM 且 ≥ 2048 位；不要传证书 |
| `scopes_not_allowed` | 论坛 `allow_user_api_key_scopes` 是否包含 `read,write,session_info,notifications` |

## 参考

- [Discourse Apple Authentication](https://meta.discourse.org/t/discourse-apple-authentication/171485)
- [discourse/discourse-apple-auth](https://github.com/discourse/discourse-apple-auth)
- [Apple: Generate and validate tokens](https://developer.apple.com/documentation/signinwithapplerestapi/generate-and-validate-tokens)
- [Apple: Sign in with Apple REST API](https://developer.apple.com/documentation/signinwithapplerestapi)
- [Google Cloud: Signing in users with Apple on iOS（nonce 说明）](https://docs.cloud.google.com/identity-platform/docs/ios/apple)
