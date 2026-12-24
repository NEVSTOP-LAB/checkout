# checkout

在 `actions/checkout` 之前先探测一个当前可用的 `github.com` 前端 IP，通过 Git 的 `http.curloptResolve` 固定该 IP，再调用原版 `actions/checkout`。面向国内网络环境下自建的 Linux / Windows runner，避免默认 DNS 解析到不可用 IP 导致 `git fetch` 超时或空响应。

## 用法

```yaml
steps:
  - uses: NEVSTOP-LAB/checkout@v1
    with:
      fetch-depth: 1
```

除 `actions/checkout` 的原有输入外，额外支持：

| 输入 | 默认值 | 说明 |
| --- | --- | --- |
| `probe-extra-candidates` | 空 | 额外的 `github.com` 候选 IP，空白、逗号或分号分隔 |
| `probe-timeout` | `5` | 单个候选 IP 的探测超时秒数 |
| `probe-fallback` | `unpinned` | 所有候选都失败时：`unpinned` 不固定 IP、退回原版走系统 DNS；`fail` 直接失败 |

输出除原版 `ref`、`commit` 外，新增 `selected-ip`（探测选中的 IP，未选中时为空）。

## 原理

1. 收集候选 IP：`candidates.txt` 种子列表 + `probe-extra-candidates` + 系统对 `github.com` 的解析结果。
2. 用 `curl -I --resolve github.com:443:<IP> https://github.com/` 并发探测；保留默认证书校验，要求 curl 退出码为 0 且 HTTP 状态码为 2xx/3xx，再按 `time_total` 选最快的一个。只测 TCP/TLS 握手不够，坏 IP 也可能完成握手。
3. 通过 `GITHUB_ENV` 注入 `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_n=http.curloptResolve` / `GIT_CONFIG_VALUE_n=github.com:443:<IP>`；嵌套调用的 `actions/checkout` 的 `git fetch` 会继承该配置。URL、Host、SNI 仍是 `github.com`，TLS 校验不降级，token 不暴露。
4. Linux 探测脚本为 `probe.sh`（bash + curl）；Windows 为 `probe.ps1`（Windows PowerShell 5.1 + curl.exe，找不到 `curl.exe` 时尝试 Git 自带的 curl）。全部候选失败时默认不写 pin，行为退回原版。

## 要求与限制

- 自托管 runner 需要 Git ≥ 2.37（`http.curloptResolve` 的最低支持版本）、curl 与 CA 证书；Windows 需要 `curl.exe`（Windows 10/11 与 Server 2019+ 自带，或 Git for Windows 自带）。低于 2.37 的 Git 会静默忽略该配置，探测仍会输出 `selected-ip`，但 pin 不生效，请先升级 Git。
- 嵌套的 `actions/checkout` 在 `action.yml` 里按提交 SHA 固定，升级时随 action 一起更新。
- 固定的 IP 只对本次 job 内 `github.com` 的 HTTPS git 操作生效；`api.github.com`、`codeload.github.com`、LFS、submodule 及其他域名不受益，由 runner 自身网络条件决定。
- 如果某些时段所有候选 IP 都被阻断（如 SNI 层面的重置），选 IP 无效，应改用稳定的代理或镜像。
- 自建 runner 建议设置 `ACTIONS_RUNNER_ACTION_ARCHIVE_CACHE`，让 action 归档走本地缓存，减少自身下载失败；否则每个 job 仍要重新下载 action。
- `candidates.txt` 是候选来源而不是信任来源；IP 失效或新增时更新该文件即可。

## 验证

`.github/workflows/validate.yml` 在两个自托管 runner 上运行：`[self-hosted, linux, x64]` 与 `[self-hosted, Windows, X64]`。每个 job 先用原版 `actions/checkout` 取 action 源码，再用本 action 检出到 `target`，校验文件、`selected-ip` 与 `commit` 输出。
