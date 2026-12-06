# frozen_string_literal: true

# name: discourse-apple-app-login
# about: iOS App 内原生 Apple 登录（Sign in with Apple）。App 拿系统 Apple 账号的 identityToken，插件用 Apple JWKS 本地验签，按 sub 找已绑定 Apple 的论坛用户，再签发用户 API Key。只做原生接口，网页 Apple 登录 / 注册仍由 Discourse 内置的 discourse-apple-auth 负责。
# version: 0.2.0
# authors: 徐晓伟<xuxiaowei@xuxiaowei.com.cn>
# url: https://cnb.cool/xuxiaowei.com.cn/discourse-apple-app-login

require_relative "lib/apple_app_login/id_token"
require_relative "lib/apple_app_login/user_api_key_issuer"

enabled_site_setting :apple_app_login_enabled

after_initialize do
  # 插件 app/controllers 下的控制器不会被自动加载，必须显式 require；
  # 否则路由能匹配，但会报 uninitialized constant AppleAppLogin::NativeController（404）。
  require_relative "app/controllers/apple_app_login/native_controller"

  Discourse::Application.routes.append do
    get "/apple-app-login/status" => "apple_app_login/native#status"
    post "/apple-app-login/challenge" => "apple_app_login/native#challenge"
    post "/apple-app-login/user-api-key" => "apple_app_login/native#create"
    # 未绑定 Apple 的用户在 App 内完成注册：先拿 registration_ticket + SMS 注册 token，
    # 再交给这里建号、绑手机号、绑 Apple、签发 api_key。
    post "/apple-app-login/register" => "apple_app_login/native#register"
  end
end
