# Discourse Apple App 登录插件

这个插件给 **iOS App 内原生 Sign in with Apple** 提供登录与可选注册接口：App 用系统 Apple 账号拿到
`identityToken`，插件用 Apple 公开的 JWKS 本地验签，按 `sub` 找到论坛用户并签发用户 API Key。

- 已绑定 Apple 的用户：App 内一键登录；
- 未绑定用户：默认返回 `not_linked`，引导去网页注册 / 绑定；开启
  `apple_app_login_registration_enabled` 且 `discourse-sms` 打开
  `sms_require_phone_on_app_signup` 后，插件返回一次性 `registration_ticket`，App 收集用户名、
  手机号、短信码和条款后调 `/apple-app-login/register`，在 App 内完整建号（建号、绑手机号、
  绑 Apple、签发 api_key）；
- 网页 Apple 登录 / 注册 / 绑定已有账号仍由 Discourse 内置的
  [`discourse-apple-auth`](https://github.com/discourse/discourse-apple-auth) 负责；
- 手机号验证 / 绑定由 [`discourse-sms`](https://cnb.cool/xuxiaowei.com.cn/discourse-sms) 负责。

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

未绑定时：

- 注册已开启（本插件 `apple_app_login_registration_enabled` + SMS 的
  `sms_require_phone_on_app_signup` + Apple 返回已验证邮箱）：返回 `not_linked` +
  `registration_ticket`，App 打开注册页，拿到 SMS `registration_token` 后调
  `/apple-app-login/register` 建号；
- 注册未开启或 Apple 没有返回邮箱：只返回 `not_linked`，App 给「去论坛网页注册 / 绑定」入口
  （打开应用内 `/user-api-key/new`）；老用户仍可在论坛访问 `/auth/apple`，或在
  「偏好设置 → 关联账号」里绑定 Apple。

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
| `apple_app_login_registration_enabled` | false | 允许未绑定 Apple 用户在 App 内完成注册；需要 `discourse-sms` 开启 `sms_require_phone_on_app_signup` |
| `apple_app_login_allow_pending_users` | false | 允许 active 但未通过管理员审核的用户登录；会绕过 `must_approve_users` 的登录拦截，仅用于调试，生产不建议开启 |

`status` 返回：

```json
{
  "plugin": "discourse-apple-app-login",
  "version": "0.2.4",
  "enabled": true,
  "native": true,
  "bound_only": false,
  "web": true,
  "registration": true
}
```

- `enabled`：总开关；
- `native`：总开关 + 原生开关 + aud 白名单都就绪；
- `web`：Discourse 内置的 `discourse-apple-auth` 是否开启（供 App 在 `not_linked` 时决定是否引导去网页）；
- `registration`：是否允许未绑定用户在 App 内完成注册；
- `bound_only`：注册关闭时为 `true`（只对已绑定用户签发）；注册开启时为 `false`。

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
| `apple_app_login.pending_approval` | 403 | 待管理员审核；可先审核账号，或开启 `apple_app_login_allow_pending_users` |
| `apple_app_login.second_factor_required` | 403 | 账号启用了两步验证，原生登录不绕过 |
| `apple_app_login.scopes_missing` / `scopes_not_allowed` | 422 | scope 缺失或不在站点白名单 |
| `apple_app_login.public_key_invalid` | 422 | 公钥不是 RSA 或小于 2048 位 |
| `apple_app_login.client_id_invalid` | 422 | `client_id` 为空或过长 |
| `apple_app_login.internal` | 500 | 兜底，日志有 `[apple-app-login]` 前缀 |

## App 内完成注册（0.2.0+）

前置：

- `apple_app_login_enabled` / `apple_app_login_native_enabled` /
  `apple_app_login_registration_enabled` 全开；
- `discourse-sms` 已启用，并打开 **`sms_require_phone_on_app_signup`**（与网页注册的
  `sms_require_phone_on_signup` 分开）；
- App 请求 Apple 时带 `email` scope（用户隐藏邮箱时是 `@privaterelay.appleid.com` 中继地址）。

流程：

1. `/apple-app-login/user-api-key` 验签后查不到绑定 → 返回
   `{ error: "apple_app_login.not_linked", registration: true, registration_ticket, email,
   email_verified, suggested_username, registration_fields }`；票据 10 分钟有效、一次性；
   `registration_fields` 是论坛 `UserField.where(show_on_signup: true)` 的公开定义
   （id / name / description / field_type / required / options / max_length），App 按它渲染注册表单；
2. App 调 `discourse-sms` 的 `/sms/app/registration/send_code` + `verify_code`（Captcha + 短信），
   拿 `phone_number` 与 `registration_token`；
3. App 调 `POST /apple-app-login/register`，字段：

| 字段 | 必填 | 说明 |
|--|--|--|
| `registration_ticket` | 是 | 第 1 步返回的票据 |
| `username` | 是 | 论坛用户名；App 用 `suggested_username` 预填 |
| `name` | 否 | 昵称 |
| `sms_phone` | 是 | SMS 插件返回的规范化手机号 |
| `sms_registration_token` | 是 | SMS 插件返回的一次性注册 token |
| `user_fields[<id>]` | 视字段 | 按 `registration_fields` 渲染的论坛 UserField 值；必填字段（如 `confirm` 的同意条款）缺失会返回 `user_field_required` |
| `nonce` | 是 | 与本次 `prepareNative` 的 nonce 一致（用于 api_key payload 解密校验） |
| `public_key` / `padding` / `scopes` / `client_id` / `application_name` / `push_url` | 同登录 | 复用登录时的授权参数 |

4. 插件校验票据 + SMS token，按论坛设置建号（`allow_new_registrations` / `invite_only` /
   `must_approve_users` / 用户名规则 / 邮箱），写手机号绑定和 Apple 关联；
5. `must_approve_users` 时返回 `pending_approval`（不签 key）；否则返回加密 api_key payload。

注册错误码：

| error | HTTP | 含义 |
|--|--|--|
| `apple_app_login.registration_disabled` | 404 | 本插件或 SMS 的 App 注册开关未开 |
| `apple_app_login.registration_expired` | 422 | 票据不存在 / 过期 / 已用 |
| `apple_app_login.email_required` | 422 | Apple 没有返回已验证邮箱 |
| `apple_app_login.terms_required` | 422 | 旧版兼容错误；新流程用 `user_field_required` |
| `apple_app_login.user_field_required` / `user_field_invalid` | 422 | 论坛必填 UserField 未填 / 值不合法 |
| `apple_app_login.username_required` / `username_taken` / `username_invalid` | 422 | 用户名缺失 / 被占用 / 不合规则 |
| `apple_app_login.email_taken` / `email_invalid` | 422 | 邮箱已注册 / 不合法 |
| `apple_app_login.sms_unavailable` / `sms_token_invalid` | 422 | SMS 插件不可用 / 注册 token 无效 |
| `apple_app_login.phone_invalid` / `phone_taken` | 422 / 409 | 手机号不合法 / 已绑定其他账号 |
| `apple_app_login.invite_only` / `discourse_connect` | 403 | 论坛只允许邀请 / 使用 DiscourseConnect |
| `apple_app_login.pending_approval` | 403 | 账号已建，等待管理员审核 |
| `apple_app_login.already_linked` | 409 | 该 Apple sub 刚刚被其他账号绑定 |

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
- App 内完成注册走 `discourse-sms` 的 `/sms/app/registration/*`，由本插件在 `/register` 里调用
  `DiscourseSms::Registration.complete!` 写入手机号绑定；仍要求短信验证码与论坛条款。

> 不要用「手机号 + 假邮箱」自动建号：论坛的邀请制、审核、条款、实名验证都会被绕过，
> 而且 `discourse-sms` 已经提供了 `sms_require_phone_on_app_signup` / `sms_require_phone_on_signup` 与一次性注册 token。

## 测试矩阵

| 维度 | 用例 |
|--|--|
| Token | 有效 / 过期 / 错误签名 / 错误 iss / 错误 aud / 错误 nonce / 缺 sub / 未知 kid |
| 重放 | 同一 identityToken 第二次请求 → `token_replayed` |
| 绑定 | 已绑定 → 成功；未绑定 → `not_linked`；网页 Apple 注册的账号 → 原生能登录 |
| 注册 | 注册开关开 / 关；Apple 有 / 无邮箱；用户名占用；手机号占用；`must_approve_users`；`invite_only` |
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
