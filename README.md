# checkout

[![Release](https://img.shields.io/github/v/release/NEVSTOP-LAB/checkout?style=flat-square)](https://github.com/NEVSTOP-LAB/checkout/releases)
[![Validate](https://github.com/NEVSTOP-LAB/checkout/actions/workflows/validate.yml/badge.svg?branch=main)](https://github.com/NEVSTOP-LAB/checkout/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-yellow.svg?style=flat-square)](LICENSE)
[![Contributions welcome](https://img.shields.io/badge/contributions-welcome-brightgreen.svg?style=flat-square)](CONTRIBUTING.md)
[![Security Policy](https://img.shields.io/badge/security-policy-blue.svg?style=flat-square)](SECURITY.md)
[![GitHub stars](https://img.shields.io/github/stars/NEVSTOP-LAB/checkout?style=flat-square&logo=github)](https://github.com/NEVSTOP-LAB/checkout/stargazers)

在 `actions/checkout` 之前自动发现并验证可用的 `github.com` 前端 IP，再交给原版 `actions/checkout` 检出代码；检出失败时换 IP 整轮重试。面向国内网络环境下自建的 Linux / Windows runner。

## 用法

```yaml
steps:
  - uses: NEVSTOP-LAB/checkout@v1
    with:
      fetch-depth: 1
      probe-retries: 3
```

除 `actions/checkout` 的原有输入（全部透传、默认值一致）外，额外支持：

| 输入 | 默认值 | 说明 |
| --- | --- | --- |
| `probe-extra-candidates` | 空 | 额外的 `github.com` 候选 IP，空白、逗号或分号分隔 |
| `probe-timeout` | `5` | 单个候选 IP 的 `curl` 探测超时秒数 |
| `probe-fallback` | `unpinned` | 单轮无可用候选时：`unpinned` 退回系统 DNS；`fail` 直接失败 |
| `probe-retries` | `3` | “探测 → checkout”最大尝试次数（含首次），展开上限 5 次 |
| `probe-rounds` | `2` | 单次尝试内最多探测轮数（范围 1–3）；所有候选失败后等待再重新发现与验证 |
| `probe-retry-delay` | `2` | 探测轮之间及外层重试前的退避基数秒数；外层退避线性递增，上限 10s |

输出保留原版 `ref`、`commit`，新增 `selected-ip`（成功轮次选中的 IP，未固定时为空）。

## 原理

- **候选发现**：运行时通过 AliDNS 多地区 ECS DoH、DNSPod/Cloudflare DoH、公开 hosts 列表与系统解析获取候选，过滤非公网 IPv4，不依赖静态 IP 列表。
- **验证选 IP**：对候选做两次 `curl -I`（两次都必须成功，按两次耗时的较大值排序，过滤瞬时抖动 IP），再分批执行真实 `git ls-remote`（固定候选 IP、8s 超时），取 git 验证最快者。
- **固定与安全**：通过 `GIT_CONFIG_*` 注入 `http.curloptResolve=github.com:443:<IP>`；Host/SNI 与 TLS 校验保持 `github.com` 不降级，探测匿名、不携带 token。
- **整轮重试与退避**：每次尝试内 `probe-rounds`（默认 2）轮发现→验证全部失败时，等待 `probe-retry-delay` 后重试；外层 `probe-retries`（默认 3）在 checkout 失败后按 `probe-retry-delay × (attempt-1)`（上限 10s）退避再重试，并排除上一轮 IP，全部失败才报错。
- **Windows 适配**：探测与内嵌 checkout 期间额外注入 `http.sslBackend=schannel`，覆盖旧系统配置残留的 `openssl`；动作结束前恢复环境。
- **清理**：动作结束前（含全部 checkout 失败的路径）恢复调用前的 `GIT_CONFIG_COUNT` 并清空 `PROBE_GIT_CONFIG_BASE`/`PROBE_EXCLUDED_IPS`/`PROBE_ATTEMPT_COUNT`，不把 IP pin 或 `sslBackend` 覆盖留给后续步骤；探测临时目录随脚本退出删除。仓库凭据持久化仍遵循 `actions/checkout` 的 `persist-credentials`（默认 `true`，job 末尾 post 步骤清理）；需要完全不在工作区保留凭据配置时传 `persist-credentials: false`。
- **日志表达**：探测阶段内部重试轮只记录普通日志；嵌套 checkout 通过 `NODE_OPTIONS=--require=quiet-errors.cjs` 把失败尝试的 `::error::` 注解降级为 `[previous attempt error]` 普通日志行，不改变退出码或输出。重试成功时只发一条黄色 warning 说明经重试成功；全部尝试失败时由最终步骤发出唯一的红色错误注解。

## 要求与限制

- 需要 Git ≥ 2.37、curl 与 CA 证书；Windows 需要 `curl.exe`（缺失时回退 Git 自带 curl）。Git 低于 2.37 时 pin 会静默失效。
- 嵌套的 `actions/checkout` 固定为 `v4.2.2`：它使用旧式 `http.extraheader` 持久化凭据，可被下游 action 中较老的 `actions/checkout@v4.1.1` 等正常清理；新版 `v4.4.0+` 的 `includeIf` 凭据文件会被老版本残留并导致 `Duplicate header: "Authorization"`。
- `allow-unsafe-pr-checkout` 为兼容上游输入而保留，但嵌套的 `v4.2.2` 不支持该选项，会被忽略；需要此安全选项时请直接使用更新的 `actions/checkout`。
- 只影响 job 内 `github.com` 的 HTTPS git 操作；`api.github.com`、`codeload.github.com`、LFS、submodule 及其他域名不受益。
- 若某时段所有候选 IP 都被阻断（如 SNI 层面的重置），选 IP 无效，应改用代理或镜像。
- 每轮 git 验证正常约 1–2s，网络差时可能分批超时到约 30s；建议自建 runner 设置 `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`。
- 公开 hosts 列表仅作为候选来源，不构成信任根；最终仍由 GitHub 证书校验保护。

## 验证

`.github/workflows/validate.yml` 在 `[self-hosted, linux, x64]` 与 `[self-hosted, Windows, X64]` 上运行，校验检出结果、`commit`、动作结束后的清理（pin 不可见、`PROBE_*` 为空）以及 runner Git 版本 ≥ 2.37；若探测无候选但 fallback `unpinned` 检出成功，也视为通过并记录 notice。

## 参与

欢迎提交 issue 与 PR，开发约定见 [CONTRIBUTING.md](CONTRIBUTING.md)；安全问题请按 [SECURITY.md](SECURITY.md) 私下报告；项目采用 [MIT License](LICENSE)。
