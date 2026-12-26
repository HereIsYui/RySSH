# RySSH

RySSH 是 Mac 上的 SSH 和 SFTP 客户端。你可以在同一个窗口里管理服务器、运行交互式终端、浏览远端文件和传输文件，也可以从 Codex、Cursor 等本地 MCP 客户端选择服务器，用中文查询磁盘、服务状态和日志。桌面应用和命令行共用本机清单。

## 在 Mac 窗口里使用

1. 双击 **RySSH.app**。在「服务器」中点「添加服务器」，填写地址、用户名和认证方式，或从 OpenSSH 配置批量导入别名。可在搜索框右侧切换卡片或列表视图。用密码登录时，选「账号密码」并直接输入 SSH 用户和密码。
2. 在「服务器」或分组里双击主机，打开 SSH 会话标签，查看连接、指纹核对、身份验证和终端启动进度。首次连接时核对服务器指纹，再点 **信任并连接**。需要密码时在弹窗中输入。直连账号可选仅本次使用，或在本机加密保存。连接成功后，终端铺满标签栏下方的窗口。顶部可切换会话，点击「工作区」回到清单。底栏显示连接状态和地址，支持目录上报的 Shell 还会显示最近一次提示符所在的目录。点击「SFTP」可打开同一台服务器的文件，点击「问 AI」可直接在终端中提问。
3. 在「SFTP 文件」里双击主机，进入远端目录，选择文件下载到 Mac，或上传一个本机文件。同一文件窗口复用连接，传输时可以查看字节进度、取消传输，或在失败后重试。上传遇到远端同名文件会提示，下载替换已有本地文件时使用系统保存对话框。远端账号需有相应的文件权限，SSH 服务需开启 SFTP 子系统。
4. 打开侧栏的「MCP 连接」，选择你使用的编辑器，按页面提示复制并添加配置。连接后可以在项目对话里按主机名查询。

SSH 断开后可以查看历史输出、打开连接日志或点「重新连接」。如果主机的地址、端口、账号或认证方式已经更改，请从清单重新打开，避免旧标签连到不同的目标。

SSH 终端和 SFTP 会话默认在连续 30 秒没有收到服务器数据时发送保活消息，减少空闲掉线。使用 OpenSSH 别名时，RySSH 沿用已有的正数保活间隔和重试次数。若要为某台主机关闭保活，请在对应别名下将 `ServerAliveInterval` 和 `ServerAliveCountMax` 都设为 0。

### 确认后直接查询服务器状态

在 SSH 终端的空白提示符直接输入“看看这台服务器的状态”，按回车。核对预览中的主机、连接地址或 SSH 别名，以及要读取的指标，按 **Y** 确认或 **N** 取消。中文结果会写入当前终端的滚动记录，包括开机时长、最近 1 / 5 / 15 分钟的平均负载、内存用量和根分区可用空间。也可以只问“内存还剩多少”或“磁盘还有多少空间”。

RySSH 用当前会话所选主机的登录配置另开一条只读 SSH 连接。常见问法可直接使用，状态结果在本机整理。配置模型后，模型还可识别其他表述，你可以继续针对这次结果提问。

### 让 AI 写命令、执行并用中文回答

1. 打开 **设置 → AI 模型设置**。也可以按 **⌘,** 打开设置。填写 API 密钥后，在 **选择模型 → 从服务获取** 中搜索当前服务返回的模型 ID。OpenAI 也提供常用模型预设。也可使用兼容服务或本机模型，填入对应的 API 基础地址和模型 ID。本机服务支持留空密钥。
2. 在目标服务器的 Bash 或 zsh 提示符输入“看看哪个进程最占内存”，按回车。核对主机、完整命令和模型，按 **Y** 执行。也可以按 **E** 在终端里修改命令，例如把日志行数从 100 改为 20。按回车看修改后的整条命令，再按 **Y** 执行。按 **Esc** 取消。
3. RySSH 使用该主机的登录配置新开一条非交互式 SSH 连接，执行这条命令，并把问题、命令、退出码和有限长度的输出交给已显示的模型。执行输出、退出码和中文回答会依次出现在命令下面，可向上滚动查看。解读失败时按 **R** 可用刚才的结果重试解读。

手动运行的命令也可以问。例如 `nginx -t` 报错后，在同一个终端输入“刚才为什么报错？”。RySSH 会把上一条可解读命令的文本、当时的目录、退出码和一段输出发给配置的模型，直接用中文解释。全屏程序、需要继续输入的命令以及受保护的凭据输入会跳过采集；遇到这些情况，可以在问题里粘贴想分析的几行报错。

同一 SSH 标签保留最近四轮已完成的问答。问过“哪个进程最占内存”后，可以接着问“它是哪个服务启动的？”。模型可以引用这一轮的 PID 和输出，新的命令仍需单独确认。每个标签独立保存在内存里，切回来可以继续，关闭或重新连接会清空。

RySSH 会在预览中显示执行目录。从 Bash 或 zsh 提示符提问时使用当时所在的目录（例如先执行 `cd /srv/app`，再问“这个目录占了多少空间”）。在未识别提示符的普通终端界面按 **⌘I** 提问时使用登录初始目录。执行时限为 30 秒。要使用交互终端的临时环境变量或运行需要键盘输入的程序，可在预览时按 **F** 填入空白提示符，或复制命令后手动运行。在「设置 → AI 命令助手」中也可以生成和复制命令。发给模型的标准输出和标准错误各最多 12 KiB，RySSH 会遮盖能识别的常见凭据字段。

这个助手在 RySSH 内独立使用，无需绑定 Codex 项目。AI 密钥以 AES-256-GCM 加密保存在本机 RySSH 的 Application Support 目录；随机加密密钥由当前 macOS 用户保管。能读取该用户全部文件的程序也可能取得解密材料。旧版用户可以在模型设置中点「迁移旧钥匙串密钥…」，或重新输入一次并保存。自定义服务需要兼容 `POST /chat/completions`，远程地址使用 HTTPS，本机回环地址也可使用 HTTP。默认的 OpenAI 接口使用 Chat Completions。[接口文档](https://developers.openai.com/api/reference/resources/chat)

### 在 SSH 终端用中文查状态

在 Bash 或 zsh 的空白提示符上直接用中文开头提问，例如“这个目录占了多少空间”。问题显示在终端光标处。按回车预览，按 **Y** 确认，按 **Esc** 取消。像 `ls 中文目录` 这样的命令照常输入。用英文开头提问，或在其他 Shell 中提问，可以先按 **⌘I**。

如果上一条命令还没结束，提前输入的中文问题会等到下一个提示符出现。若前台程序正在等你输入中文原文，可按 **⌥↩** 把这一行交给它。

从源码构建需要 macOS、Xcode 或 Command Line Tools（含 Swift）、Node.js 22.13+ 及系统 OpenSSH。在仓库运行 `npm ci`、`npm run desktop:build`，生成当前 Mac 架构的 `dist/RySSH.app`。应用包包含 Node 和 MCP 程序，安装到固定位置后即可复制 MCP 配置。服务状态和日志查询面向使用 systemd 的 Linux 主机。

## 从 Termius 迁移

在 RySSH 的「服务器」页面选择 **导入 → 从 Termius 导入**。向导会先显示主机、地址、分组和登录方式，点 **确认导入** 才会写入清单。

| 清单来源 | 操作 |
| --- | --- |
| Termius 窗口 | 在这台 Mac 上解锁 Termius，打开 **Hosts**，关闭正在编辑的面板。若当前在子组内，点顶部 **All hosts**，清除搜索和标签筛选。回到 RySSH，选择「Termius 窗口」并点「读取预览」。首次使用时，在系统设置的「隐私与安全性 → 辅助功能」中允许 RySSH。 |
| 本地文件 | 选择已有的 UTF-8 CSV 或 OpenSSH 配置文件，包括旧版 Termius CLI 生成的 `sshconfig`。使用 SSH 别名的条目会继续引用选定的配置文件，请将文件保存在固定位置。 |
| 粘贴清单 | 直接粘贴带表头的 CSV。至少提供 `Address` 或 `Hostname`。列出多个分组时，在每台主机的 `Group` 列填入组名或完整路径。 |

**窗口读取的范围。** RySSH 逐个打开当前列表中能识别的 SSH 主机编辑面板，读取公开的地址、端口、用户名、直接父组和密钥标签。清单很长时，Termius 可能只加载屏幕附近的行。请核对预览数量，缺少时可滚动到下一屏或进入相应分组再读一次。窗口只显示父组名称时，更上层的路径需要另行核对。已有覆盖全部主机的 CSV 时，可一次导入整份清单并保留 `团队/生产` 这样的分组路径。Termius 官方的 CSV 教程描述的是把数据导入 Termius。[Termius 主机导入说明](https://docs.termius.com/getting-started/import-existing-hosts)

使用跳板、代理或无法确认直连的主机，请查看「导入提示」，在本机 OpenSSH 配置中核实路由后，通过「从 SSH 配置导入」添加对应别名。相同主机重新导入可追加到分组；同名但连接资料冲突的行会在预览中列出并跳过。

**登录资料。** 对于密钥登录，在预览的「匹配本机私钥」中为标签选择本机文件或粘贴私钥，然后点「更新预览」。同标签的主机可共用这把密钥，也可以使用自己的 `ssh-agent` 或默认 SSH 密钥。对于密码登录，CSV 可写 `Auth=password` 并填入用户名。窗口里的密码框不会被读取。如果预览提示登录方式待确认，而这台主机平时用密码登录，请在导入后编辑主机，选「账号密码」并填写密码。CSV 只需填写公开连接资料，RySSH 会跳过其中的密码、私钥正文和私钥口令。

下面的两行示例使用同一个项目的两个分组，可直接用作「粘贴清单」的格式参考。

```csv
Label,Address,Port,Username,Group,KeyLabel,Auth
商城预演,stage.example.com,22,ops,商城/预演,部署密钥,key
商城测试,test.example.com,2222,ops,商城/测试,,password
```

点 **确认导入** 后，可以查看导入结果和新增分组。登录资料可在服务器详情或「设置 → 批量配置登录」中补齐。

### 一次为多台已导入的主机配置登录

在 RySSH 打开「设置 → 批量配置登录」，找到对应的密钥标签。

- **手上有私钥文本**，复制整段私钥，包括 `-----BEGIN … PRIVATE KEY-----` 和 `-----END … PRIVATE KEY-----` 两行。点标签旁的「粘贴私钥」，在弹窗点「从剪贴板粘贴」或按 ⌘V。点「使用此私钥」，核对主机后点「应用所选私钥」。同标签且还缺私钥的主机会一起配好。
- **手上有私钥文件**，可以为标签选一个文件，也可以一次选择多份文件。文件名与 Termius 密钥标签一致时会自动匹配。

单台主机可在添加或编辑窗口直接粘贴。RySSH 将粘贴的私钥保存到这台 Mac 的 `~/.ryssh/identities/`（自定义清单目录时为 `RYSSH_HOME/identities/`）。只有当前用户可以读写密钥文件。已有的私钥口令会保留，清单只记录文件路径。

对于使用同一个 SSH 登录密码的主机，在密码页勾选对应的用户名和地址，输入一次密码即可。RySSH 会在本机加密保存登录凭据。各台主机的原密码不同，就按不同密码分别处理。这个操作只配置本机登录，不会去服务器修改密码。

如果普通密钥只存在 Termius 中，可先查看该密钥在当前版本是否提供用户可用的私钥导出方式。Termius 的「Export to host」会把**公钥**写入远端服务器。已有本机私钥的用户可以直接使用上面的文件匹配；若打算换用新的登录密钥，则需要先在相应服务器上授权新公钥。有关操作的区别，见 [Termius 密钥与证书说明](https://docs.termius.com/keychain/ssh-keys-and-certificates#export-an-ssh-key-to-a-server)。

### 用命令行迁移

下面的命令在 RySSH 仓库目录运行。把示例文件和项目路径换成实际路径。先核对预览，再把返回的 `snapshot` 字符串粘入第二条命令。

```sh
./bin/ryssh.js termius preview --file "$HOME/Downloads/hosts.csv" --group "未分组"
./bin/ryssh.js termius import --file "$HOME/Downloads/hosts.csv" --group "未分组" --snapshot "粘贴上一步的 snapshot"
./bin/ryssh.js group list
```

`--group` 用于安排缺少分组的主机，默认组名是「Termius 导入」。用现有 SSH 配置时，把 `--file` 指向对应文件。CSV 的密钥标签可以用 `--identity-map '["部署密钥","/绝对路径/私钥文件"]'` 对应到本机文件；每个标签传一次。预览和导入应使用相同的文件、分组和密钥映射。源清单或相关绑定发生变化时，请重新预览。

## 用命令行导入和分组

在 RySSH 仓库目录运行以下命令，将本机 SSH 配置里的两台主机放到同一个组。

```sh
./bin/ryssh.js host import --service nginx.service
./bin/ryssh.js host list
./bin/ryssh.js group add 商城测试 web-dev worker-dev
```

- 导入按具体的 `Host` 别名去重，已有同名记录会保留。导入器读取指定的单个文件，跳过 `Host *` 等通配项。若使用 `Include`，可对包含实际别名的文件运行 `host import --file "$HOME/.ssh/config.d/shop"`。通过 `--file` 新增的主机会使用指定文件作为 SSH 配置。
- `group add` 追加成员，`group drop 商城测试 web-dev` 移出一台，`group set 商城测试 web-dev` 用列出的成员替换整组。
- 主机换地址后，可用 `host update web-dev --hostname 新地址 --user 用户名` 保留现有分组。使用密码登录时，新登录目标需要单独保存密码。
- `host services web-dev nginx.service api.service` 配置这台主机可查询的两个服务。只传主机名会清空允许查询的服务。

## 密钥与本机加密密码

已有 SSH 别名可继续使用本机的密钥或 `ssh-agent`。也可以登记直连主机，自行指定用户名、端口和私钥路径。直连模式使用填写的参数。依赖 `ProxyJump` 等 SSH 配置时，请添加 SSH 别名。

```sh
./bin/ryssh.js host add 预演机 --hostname stage.example.com --user ops --port 22 --identity "$HOME/.ssh/id_ed25519"
```

只用密码登录的主机可选 `password`。用真实的地址、用户名和端口替换示例。在**自己的交互终端**录入密码，RySSH 按用户名、地址和端口加密保存密码。相同目标的不同清单名称共用这条密码。 已保存在旧版钥匙串的密码可通过主机菜单的「迁移旧钥匙串密码…」单独迁移。也可以在编辑服务器时重新输入一次。第一次使用 `--verify` 核对指纹时可能需要手动输入密码。

```sh
./bin/ryssh.js host add 测试机 --hostname test.example.com --user ops --auth password
./bin/ryssh.js host password 测试机
./bin/ryssh.js host connect 测试机 --verify
./bin/ryssh.js host connect 测试机
./bin/ryssh.js host connect 测试机 --chinese-queries
```

停用密码主机时，如果这个登录目标的密码也要删除，**先删本机密码，再删清单条目**。仅删除条目会把主机移出所有分组，本机密码仍保留。

```sh
./bin/ryssh.js host password 测试机 --forget
./bin/ryssh.js host remove 测试机
```

## 在 AI 编辑器中接入 RySSH

在 RySSH 侧栏打开「MCP 连接」，选中你正在用的客户端。页面会显示该客户端的配置位置、复制按钮和官方说明。若配置文件中已有其他服务，把 `ryssh-inventory` 合并进去。添加后，可以先问“列出 RySSH 的服务器”，再按名称选一台查询。

内置预设包括 Codex、Cursor、VS Code / GitHub Copilot、Claude Code、Windsurf / Devin Desktop、JetBrains AI Assistant、Zed、TRAE、腾讯 CodeBuddy IDE、Qoder、Google Antigravity、Gemini Code Assist、OpenCode 2、Kiro、Cline 和 Continue。

- **Codex**。打开「设置 → MCP 服务器 → 添加服务器」，选择 STDIO。填入 RySSH 显示的名称 `ryssh-inventory`、命令和参数，保存后重启。也可复制 TOML 合并到 `~/.codex/config.toml`。[Codex MCP 文档](https://learn.chatgpt.com/docs/extend/mcp)
- **Cursor**。把配置中的 `ryssh-inventory` 添加到 `~/.cursor/mcp.json` 的 `mcpServers`，即可在各项目使用。仅供单个项目使用时，可写到该项目的 `.cursor/mcp.json`。[Cursor MCP 文档](https://cursor.com/docs/mcp)
- **VS Code 和 Zed**。在 VS Code 中选择与你当前 Copilot 会话对应的配置。项目的 `.vscode/mcp.json` 使用 `servers`。Zed 的设置文件使用 `context_servers`。[VS Code 配置说明](https://code.visualstudio.com/docs/agents/reference/mcp-configuration)，[Zed 配置说明](https://zed.dev/docs/ai/mcp)
- **其他编辑器和扩展**。在客户端列表中选中对应名称。比如，CodeBuddy 将配置保存在用户目录的 `~/.codebuddy/mcp.json`，Continue 可以从项目的 `.continue/mcpServers/` 加载独立的 JSON 文件。[CodeBuddy 配置说明](https://www.codebuddy.cn/docs/ide/User-guide/MCP)，[Continue 配置说明](https://docs.continue.dev/customize/deep-dives/mcp)
- **其他客户端**。添加本地 STDIO 服务，填写 Node 的绝对路径和参数数组。使用自定义清单时，传入同一个 `RYSSH_HOME`。使用 SSH 代理时，客户端需要把 `SSH_AUTH_SOCK` 传给 RySSH。

通用 STDIO 配置中的参数示例如下。实际路径可从 RySSH 复制。

```json
["/absolute/path/to/ryssh/bin/ryssh.js", "mcp", "--all-hosts"]
```

此前配置的项目级 RySSH 仍读取原来的项目绑定。新连接使用独立名称 `ryssh-inventory`，在对话中可明确指定它。

## 可以问什么

| 在对话里问 | RySSH 使用的工具 |
| --- | --- |
| 用 ryssh-inventory 列出 RySSH 的服务器。 | `list_servers` |
| 查一下商城测试机的磁盘使用率。 | `disk_usage` |
| web-dev 上的 nginx.service 在运行吗？ | `service_status` |
| 读 web-dev 上 nginx.service 最近 20 行日志。 | `service_logs` |

新连接的查询工具每次需要明确指定一台主机。日志默认读取最近 50 行，每次最多 200 行。服务查询按每台主机配置的服务名执行。服务输出和日志会进入 AI 客户端的上下文。

## 检查与排查

| 遇到的问题 | 如何检查 |
| --- | --- |
| Codex 找不到 RySSH | 在 MCP 服务器列表中检查 `ryssh-inventory` 是否已启用。用 RySSH 的「MCP 连接」核对命令和参数，保存后重启客户端。 |
| 列表为空或分组不对 | 在对话里指定 `ryssh-inventory` 列表，再用 `host list` 和 `group list` 对照本机清单。默认清单位于 `~/.ryssh/ryssh.sqlite3`。若使用 `RYSSH_HOME`，CLI 与 MCP 客户端须指向同一个仅本人可访问的目录。 |
| 能看到主机，但 SSH 查询失败 | 在同一台 Mac 上运行 `host connect 主机名 --verify`，核对指纹、网络和登录账号。使用加密私钥时，确保启动 MCP 的客户端可访问已解锁的 `ssh-agent`。 |
| 服务无法查询或日志为空 | 先查看 `list_servers` 返回的服务名，再用人工 SSH 登录确认远端使用 systemd、单位名正确、当前账号有读取日志的权限。 |

表中的子命令前加 `./bin/ryssh.js` 即可运行。使用 `./bin/ryssh.js --help` 查看完整命令，在仓库中运行 `npm test` 执行本地测试。
