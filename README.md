# cmd_ssh - Windows SSH 主机管理器

基于 Windows 自带 OpenSSH 的轻量 SSH 登录记录管理脚本(PowerShell),配合 Windows Terminal 使用。
不引入任何第三方工具:**记录就是标准的 `~/.ssh/config`**,ssh 本身、git、VS Code Remote 都能直接使用。

## 为什么不用其他 SSH 工具

- Windows Terminal 的主题已经很好看
- 依赖系统自带 SSH,零安装、零额外依赖
- 记录落在 OpenSSH 标准位置,随时可以脱离本脚本使用

## 功能

- **登录记录自动保存**:连过的机器自动记入 `~/.ssh/config`(标准 `Host` 块),端口、用户名一并保留
- **交互式菜单**:编号选择连接、新增、重命名、删除、编辑配置、导入历史主机,表头按最长别名自动对齐
- **known_hosts 导入**:按 `i` 一键恢复历史连接过的主机,`[host]:port` 形式的端口自动还原
- **别名直连**:记录同时就是标准 ssh 别名,在任何终端 `ssh 别名` 即可连接,不依赖本脚本
- **手写配置零破坏**:脚本写入的块用 `# === myssh:begin/end ===` 标记包裹,
  手写的 config 条目、注释、`Host *` 全局段永远不会被脚本修改或删除

## 使用

### 交互式菜单

```powershell
.\myssh.ps1
```

| 按键 | 功能 |
| ---- | ---- |
| 数字 | 连接对应主机(上区 = 脚本管理的记录;下区 = 手写 config 条目,编号连续) |
| n    | 新增记录并立即连接(如 `user@host -p 2222`,可指定别名) |
| r    | 重命名记录别名(同步改写 Host 行与标记行,重命名后删除仍可用) |
| d    | 删除脚本管理的记录(手写条目不受影响) |
| e    | 用记事本编辑 `~/.ssh/config`(文件不存在会自动创建;关闭后自动校验标记块一致性,不一致时提示一键修复) |
| i    | 从 `known_hosts` 导入历史主机 |
| q    | 退出 |

### 直接连接(自动保存)

```powershell
.\myssh.ps1 user@host            # 默认端口
.\myssh.ps1 user@host -p 2222    # 指定端口(端口会一并保存)
.\myssh.ps1 -p 2222 user@host    # 参数顺序随意
.\myssh.ps1 user@host -a aliyun  # 指定别名保存(别名只用于记录,不会传给 ssh)
.\myssh.ps1 -t                   # 打印 SCP 文件传输速查 + 当前主机列表
.\myssh.ps1 -h                   # 打印帮助(用法/菜单按键/存储说明)
```

### 在任意终端使用记录

```bash
ssh 47.113.205.70-2222           # 记录别名就是标准 ssh 别名
git ssh / scp / VS Code Remote   # 同样读取这些配置
```

### 文件传输(scp)

记录别名对 `scp` 同样生效,端口自动带上;`.\myssh.ps1 -t` 可随时打印速查和当前可用别名:

```bash
scp report.pdf aliyun:/tmp/      # 上传
scp aliyun:/var/log/app.log .    # 下载到当前目录
scp -r mydir aliyun:/opt/        # 整个目录
```

## 环境要求

- Windows 10/11 + PowerShell 5.1(系统自带,中文 GBK 环境正常)
- OpenSSH 客户端(设置 → 应用 → 可选功能 → OpenSSH 客户端)
  - 未安装时也能进菜单管理记录,仅建立连接时需要;脚本会提示安装命令

## 记录存储说明

所有内容收在 `%USERPROFILE%\.ssh\` 下,符合 Windows OpenSSH 习惯:

| 文件 | 角色 |
| ---- | ---- |
| `config` | SSH 记录(标准 `Host` 块,UTF-8 无 BOM,脚本写入的块带标记) |
| `known_hosts` | 只读,`i` 导入的来源 |
| `ssh_hosts.txt` | 旧版记录文件,首次运行自动迁移进 config,之后改名 `ssh_hosts.txt.migrated` 保留(可删) |

- 配置不包含任何密码:密码登录由 ssh 交互式完成,密钥登录直接使用 `~/.ssh` 下已有的密钥
- 别名自动生成规则:`主机名-端口`(端口 22 时省略);冲突时依次追加 `-用户名`、`-2`、`-3`…
  想要友好别名:添加时用 `-a 别名`,已有记录随时按 `r` 重命名(如把 `47.113.205.70-10022` 改成 `aliyun`)

## 已解决的历史问题

1. **登录过的机器没有记录** → 连接自动保存到 `~/.ssh/config`,任何 ssh 场景可复用
2. **`-p` 指定端口后记录丢端口、无法登录** → 根因:脚本声明 `[Parameter()]` 后成为高级函数,
   PowerShell 把 `-p` 当作通用参数 `-PipelineVariable` 的缩写静默吞掉(不报错);
   现已显式声明 `-p` 参数,且连接时把记录按空白拆分为独立参数传给 ssh.exe
3. **自定义记录文件游离在 OpenSSH 体系之外** → 存储统一收敛到 `~/.ssh/config`,
   与 `known_hosts`、密钥同目录,不再产生额外文件
