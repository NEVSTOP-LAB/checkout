# checkout

在 `actions/checkout` 之前先自动发现当前可用的 `github.com` 前端 IP，通过 Git 的 `http.curloptResolve` 固定该 IP，再调用原版 `actions/checkout`。支持国内网络环境下自建的 Linux / Windows runner，并在 checkout 失败时重新探测、换 IP 重试。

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
| `probe-timeout` | `5` | 单个候选 IP 的探测超时秒数 |
| `probe-fallback` | `unpinned` | 单轮探测所有候选都失败时：`unpinned` 不固定 IP、退回原版走系统 DNS；`fail` 直接失败 |
| `probe-retries` | `3` | “探测 → checkout”的最大尝试次数（含首次），展开上限 5 次 |

输出除原版 `ref`、`commit` 外，新增 `selected-ip`（成功轮次选中的 IP，未固定时为空）。

## 原理

1. 候选 IP 在运行时自动获取，不依赖仓库内硬编码列表：
   - DoH JSON：AliDNS（`dns.alidns.com`，经 `223.5.5.5` 引导，并用多地区 `edns_client_subnet` 查询扩充候选）、DNSPod（`doh.pub`，经 `1.12.12.12` 引导）、Cloudflare（`cloudflare-dns.com`，经 `1.1.1.1` 引导）；
   - 公开 hosts 列表：`raw.hellogithub.com/hosts` 中 `github.com` 的条目；
   - 系统对 `github.com` 的解析结果、`probe-extra-candidates` 手动补充。
   各来源失败会被忽略；候选统一过滤为非公网 IPv4（排除回环、私网、链路本地、保留段）。固定解析器 IP 只用于引导 DoH 查询，不用于候选。多地区 ECS 通常能一次发现约 15 个不同前端 IP。
2. 用 `curl -I --resolve github.com:443:<IP> https://github.com/` 并发初筛；保留默认证书校验，要求 curl 退出码为 0 且 HTTP 状态码为 2xx/3xx，按 `time_total` 排序。只测 TCP/TLS 握手不够，坏 IP 也可能完成握手。
3. 对通过 curl 初筛的候选按耗时排序，分批（每批 4 个并发）执行真实 `git ls-remote https://github.com/NEVSTOP-LAB/checkout.git HEAD`：同样用 `http.curloptResolve` 固定该候选 IP，设 8s 超时，只把 git 通道也验证成功的 IP 作为最终选择，并取其中 `git ls-remote` 最快者。curl 能通不代表 git 可用，实测中会出现 curl 返回 200 但 `git ls-remote` 超时或低速的 IP；当前批次全部失败时继续测试下一批。
4. 通过 `GITHUB_ENV` 注入/更新 `GIT_CONFIG_COUNT`、`GIT_CONFIG_KEY_n=http.curloptResolve`、`GIT_CONFIG_VALUE_n=github.com:443:<IP>`。重试时原位替换该配置而不是重复追加；URL、Host、SNI 仍是 `github.com`，TLS 校验不降级。
5. 整个“探测 → checkout”循环最多执行 `probe-retries` 次（展开上限 5）：某轮 checkout 失败后，下一轮重新探测，并自动把上一轮选中的 IP 加入排除表，优先尝试其他候选；全部轮次失败时 action 以非零退出。`probe-retries: 1` 等价于不重试。
6. 单轮没有候选通过验证时的行为由 `probe-fallback` 决定：`unpinned` 会清掉本轮 pin 并按原版走系统 DNS（仍计入重试），`fail` 立即失败。

Linux 探测脚本为 `probe.sh`（bash + curl）；Windows 为 `probe.ps1`（Windows PowerShell 5.1 + `curl.exe`，找不到时尝试 Git 自带 curl，用 .NET `Process` 读取退出码）。

## 要求与限制

- 自托管 runner 需要 Git ≥ 2.37（`http.curloptResolve` 的最低支持版本）、curl 与 CA 证书；Windows 需要 `curl.exe`（Windows 10/11 与 Server 2019+ 自带，或 Git for Windows 自带）。低于 2.37 的 Git 会静默忽略该配置，探测仍会输出 `selected-ip`，但 pin 不生效，请先升级 Git。
- Windows 上探测与后续 checkout 会通过 `GIT_CONFIG_*` 显式设置 `http.sslBackend=schannel`，覆盖 Git for Windows 系统级 gitconfig 可能残留的 `openssl` 后端（新版 Git 仅支持 schannel）；即使某轮没有选出 IP，也保留该覆盖。
- 嵌套的 `actions/checkout` 在 `action.yml` 里按提交 SHA 固定；升级时随 action 一起更新。
- 固定的 IP 只对本次 job 内 `github.com` 的 HTTPS git 操作生效；`api.github.com`、`codeload.github.com`、LFS、submodule 及其他域名不受益。
- 候选发现本身依赖网络：DoH、公开 hosts 列表、系统 DNS 全部失败或结果全为不可用 IP 时，候选为空，行为退回 `probe-fallback`。公开 hosts 列表属于第三方来源，但只作为候选地址，仍由 GitHub 证书校验保护。
- 如果某些时段所有候选 IP 都被阻断（如 SNI 层面的重置），选 IP 无济于事，应改用稳定代理或镜像。
- 自建 runner 建议设置 `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`，让 action 归档走本地缓存。
- 单轮失败重试的总耗时可能较长：每次 `actions/checkout` 内部本身会重试 `git fetch`，外层重试最多叠加 `probe-retries` 轮。
- 每轮探测会额外执行 `git ls-remote` 验证（正常约 1–2s；网络差时可能分批超时到约 30s），但比直接让 checkout 失败一轮（实测约 2 分 40 秒）更快。

## 验证

`.github/workflows/validate.yml` 在 `[self-hosted, linux, x64]` 与 `[self-hosted, Windows, X64]` 上运行，校验检出文件、`selected-ip`、`commit` 以及 `git config --get http.curloptResolve`；并检查 runner 的 Git 版本满足 ≥ 2.37。
