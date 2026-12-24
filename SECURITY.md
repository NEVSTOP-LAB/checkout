# 安全策略

## 支持的版本

当前活跃主版本（`v1.x`）接受安全修复；旧版本请先升级到最新 `v1` tag。

## 报告漏洞

请通过 GitHub 仓库的 **Security → Report a vulnerability**（私密漏洞报告）提交，不要公开开 issue 或讨论细节。

报告请尽量包含：

- 受影响版本或提交哈希；
- 复现步骤与影响范围；
- 是否涉及凭据、TLS 校验或工作流权限；
- 你希望的修复方式或缓解建议（可选）。

维护者会在评估后回复；请给修复与发布留出时间，修复完成前不要公开披露。

## 范围

适用于 `action.yml`、`probe.sh`、`probe.ps1` 与验证 workflow。GitHub 平台本身、runner 操作系统或 GitHub 托管基础设施的问题请报告给对应官方渠道。

## 安全设计说明

- 探测请求匿名执行：`curl -I https://github.com/` 与公开仓库的 `git ls-remote`，不携带 `github.token`。
- 真正检出时 token 由官方 `actions/checkout` 使用，仍经 TLS 发往 `github.com`；本 action 不引入代理或自定义 CA，不关闭证书/主机名校验。
- 候选 IP 仅来自公开 DoH、公开 hosts 列表、系统解析与用户显式输入，最终由 `github.com` 证书校验保证对端身份。
- 请勿在 issue、PR 或日志中粘贴 token、cookie 或其他凭据。
