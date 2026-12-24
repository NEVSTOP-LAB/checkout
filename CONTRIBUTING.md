# 参与贡献

感谢愿意改进 `NEVSTOP-LAB/checkout`。提交前请先搜索已有 issue/PR，避免重复。

## 开发流程

1. 从 `main` 切出功能分支，不要在 `main` 直接提交。
2. 修改 `action.yml`、`probe.sh`、`probe.ps1` 或文档；新增输入/输出时同步更新 `README.md`。
3. 本地检查：
   - `bash -n probe.sh` 校验 Linux 脚本语法；
   - 在 Windows PowerShell 5.1 下解析并试跑 `probe.ps1`；
   - 确认 `probe.ps1` 保持纯 ASCII（PowerShell 5.1 会把无 BOM UTF-8 当 ANSI 读取，中文注释可能吞掉下一行）；
   - 不要关闭或削弱 TLS 证书校验，不要在脚本里输出 token/凭据。
4. 推送分支并开 PR，描述中写清背景、改动、验证方式与影响范围，关联相关 issue。
5. 等待 `validate` 在 Linux 与 Windows 自托管 runner 上通过后再合并。

## 约定

- 代码与文档使用中文或简洁英文均可，保持同一文件一致。
- 不提交密钥、token、个人路径或无关临时文件。
- 更新 `action.yml` 时保持与上游 `actions/checkout` 输入/输出兼容。
- 若改变探测、验证或重试策略，请在 PR 中说明原因并给出验证结果。

提交 PR 即表示同意以 [MIT License](LICENSE) 授权你的贡献。
