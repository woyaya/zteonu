# supervisor

轻量级服务管理器，面向嵌入式 Linux。设计参考 OpenWrt `procd` 的服务实例、respawn、停止和状态管理方式，以及 BusyBox `init` 的启动阶段和 S/K 链接习惯，但不复制二者的配置格式或 IPC 协议。

同一个可执行文件有两种身份：

- `sbin/supervisor`：常驻守护进程。由 `/bin/java`（见 [`wrapper/README.md`](../wrapper/README.md)）在运行完 `rcS` 之后 `exec` 而来，加载、启动、监控、停止和查询服务。
- `sbin/systemctl`：同一文件的硬链接。以这个名字启动时不再起守护进程，而是向运行中的守护进程发一条请求的客户端。

本文是 supervisor 的规格说明，也是服务脚本作者的参考。目录布局由 [`wrapper`](../wrapper/README.md) 传入，项目整体结构见 [顶层 README](../README.md)。

## 1. 构建与测试

supervisor 是单个 C 文件 `supervisor.c`，不依赖其他模块，可以在 Linux 主机上直接构建和测试：

```sh
make            # 生成 ./supervisor
make test       # 生成 ./supervisor 和 ./supervisor-ct 并运行 test.sh
```

- `test.sh` 在临时目录里建立隔离的服务树，不需要 root，不碰主机的 `/usr/java` 和 `/userconfig`。
- 提交前用本目录的 `.clang-format` 格式化：`clang-format -i supervisor.c`。
- 顶层 `make supervisor` 会用交叉工具链构建同一个源文件，见 `config.mak`。顶层构建不跑测试。
- `smartdns/test.sh` 用本目录构建出的 `./supervisor` 端到端测试 smartdns 的服务脚本（见 §6.5）。

## 2. 目的与范围

supervisor 负责加载、启动、监控、停止和查询 `SERVER_DIR`（`$ROOT_DIR/etc/init.d`）下的服务脚本，并按 `BOOT_DIR`（`$ROOT_DIR/etc/rc.d`）下的 S/K 符号链接决定哪些服务启用及其顺序。

提供：

- 类似 BusyBox init 的一次性启动和退出阶段；
- 基于 S/K 链接的启动和停止顺序；
- 类似 procd 的服务实例、前台进程监督、respawn、限流和状态查询；
- 通过本地 Unix domain socket 提供的管理命令；
- 服务动作超时、进程组终止和日志。

不提供：

- runlevel；
- 通用依赖图或服务 readiness 协议；
- 网络接口、挂载点或设备热插拔管理；
- 资源控制组、CPU 配额和内存配额；
- 跨设备的服务配置同步。

服务之间如果有严格依赖，服务脚本必须在 `initial` 或 `start` 中自行等待依赖。S/K 序号只表示调度顺序，不表示前一个服务已经达到业务可用状态。

## 3. 目录布局

只有一个目录参数：`ROOT_DIR`，镜像的挂载点。其余两个目录都从它推导，不能单独设置：

| 目录 | 位置 | 内容 |
|---|---|---|
| `SERVER_DIR` | `$ROOT_DIR/etc/init.d` | 服务脚本，是 `/etc` 的合并视图里的 `init.d`（设备上没有 `etc_ro`；镜像里它叫 `etc_ro/init.d`） |
| `BOOT_DIR` | `$ROOT_DIR/etc/rc.d` | S/K 符号链接，在可写配置里（`$ROOT_DIR/etc` 由 `rcS` 绑定自 `/userconfig/etc`） |

`ROOT_DIR` 的取值按以下来源，优先级从低到高：

1. 内置默认值 `/usr/java`；
2. 编译参数（`-DROOT_DIR='"/path"'`，值必须是带引号的字符串）；
3. 环境变量 `ROOT_DIR`（空字符串视为未设置）；
4. 命令行参数 `--root`。

| 命令行 | 环境变量 | 默认值 | 含义 |
|---|---|---|---|
| `--root` | `ROOT_DIR` | `/usr/java` | 镜像挂载点，其余目录从它推导 |

规则：

- 取值必须是绝对路径，否则 supervisor 拒绝启动；
- 启动时在日志中输出最终生效的目录。

编译参数是字符串宏，传给 shell 时需要转义引号：

```sh
make CPPFLAGS='-DROOT_DIR=\"/opt/fw\"'
```

另有 `--state`（默认 `/tmp/supervisor`）和 `--socket`（默认 `/tmp/supervisor/control.sock`），它们只能通过命令行设置。任何用户都可以在一棵隔离的目录树上运行 supervisor：

```sh
./supervisor --root /tmp/t/root --state /tmp/t/state --socket /tmp/t/state/control.sock
```

`supervisor help`（也可写 `-h`、`--help`）输出命令行用法并以 `0` 退出，不启动守护进程，也不创建任何文件或目录。无参数启动仍然表示启动常驻守护进程。

**boot 与 `rcS`。** 这里的「boot」指 supervisor 守护进程启动时（§7.1）按 S 链接顺序启动所有已启用服务的那一步。它没有单独的命令或参数，也不是 `rcS` 调用的。`$ROOT_DIR/etc_ro/rcS` 由 wrapper 在启动 supervisor 之前运行，supervisor 不读取、不执行它，也没有对应的参数。`rcS` 不执行 `BOOT_DIR` 里的任何东西：`rcS` 只做准备工作（挂载配置视图、firstboot、防火墙链），服务的启动顺序、重启和状态都由 supervisor 在 boot 时统一决定，通过 `initial`/`start` 动作进行。服务脚本仍然必须忽略不认识的动作并以 `0` 退出，因为 `reload` 等动作也会发给它们（本仓库的服务脚本都是这样写的）。

### 3.1 权限

supervisor 不判断也不要求自己是 root：当前是什么用户，就以什么用户运行，也不预先检查自己或服务目录、脚本的权限（仍然要求服务是带 Shebang 的普通可执行文件、头部配置合法、链接和请求格式正确）。

- 无法创建状态目录、锁文件或 socket 等必需资源时，启动失败并退出；
- 运行期间无法再在状态目录中创建文件（权限不足或只读）时，停止所有服务并以状态 `1` 退出；
- 服务自己权限不够，只表现为该服务启动失败，不会让 supervisor 退出。

`systemctl` 只允许 root 和运行 supervisor 的用户使用，见 §8。

### 3.2 约定

- 服务状态目录：`/tmp/supervisor`；管理 socket：`/tmp/supervisor/control.sock`；
- 服务通过带绝对路径解释器的 Shebang 脚本定义；
- supervisor 使用 `posix_spawn()` 创建受管进程；
- `respawn` 和 `oneshot` 服务都必须以前台进程运行，不得自行后台化；
- 只有一个常驻实例（状态目录里的 `supervisor.lock` 用 `flock` 保证）；
- 状态、限流计数和重启定时器只保存在内存中，不跨 supervisor 重启持久化。

## 4. 服务文件和配置

### 4.1 服务文件布局

一个服务只使用一个脚本文件，服务元数据和动作实现都写在该文件里：

```text
$SERVER_DIR/<name>          # 服务脚本和内嵌配置，必须是可执行的普通文件
$BOOT_DIR/S<order><name>    # 启动条目，镜像生成时或 enable 时创建；可以是任何形式（见下）
$BOOT_DIR/K<order><name>    # 退出条目，镜像生成时或 enable 时创建；可以是任何形式（见下）
```

服务脚本在只读的 `SERVER_DIR`，启用状态保存在可写的 `BOOT_DIR`，二者分离。`BOOT_DIR` 不存在等同于没有任何服务被启用，`enable` 会创建它。

服务名 `<name>` 必须匹配 `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`，不得包含 `/`、空格、控制字符或 `..`。

服务脚本必须是普通文件，本身不能是符号链接。S/K 条目可以是任何非目录的文件：符号链接（绝对或相对目标）、硬链接或普通文件。supervisor 只看条目的名字（`S<order><name>`、`K<order><name>`）决定启用哪个服务，不读取条目的目标；执行的始终是 `$SERVER_DIR/<name>`。`enable` 和镜像生成创建的符号链接用相对目标 `../init.d/<name>`（相对于 `BOOT_DIR`，即合并视图里的 `etc/init.d/<name>`）；`enable` 时这个目标不能解析到普通文件，就改用绝对目标 `$SERVER_DIR/<name>`。

### 4.2 脚本头部配置格式

supervisor 只解析 Shebang 后紧邻的 `supervisor` 元数据行，把它当数据读取，不执行、不 `source` 脚本：

```sh
#!/bin/sh
# supervisor:Type=respawn
# supervisor:Mode=parallel
# supervisor:Start=20
# supervisor:Stop=20
# supervisor:RestartSec=1
# supervisor:StartLimitIntervalSec=60
# supervisor:StartLimitBurst=5

case "$1" in
  initial) ... ;;
  start) exec /usr/java/usr/bin/example-daemon ;;
  stop) ... ;;
  cleanup) ... ;;
  uninitial) ... ;;
  reload) ... ;;
esac
exit 0
```

解析规则：

- 第一行必须是有效 Shebang，元数据必须紧跟在它后面；第一个非元数据行之后的注释不再解析；
- 一行一个 `# supervisor:Key=Value`；`#` 与 `supervisor:` 之间、`Key` 与 `Value` 两侧允许空格和制表符；
- 值不支持 shell 引号、变量展开、命令替换或反斜杠续行；空值非法；
- 键名区分大小写；重复键、未知键非法，服务配置被拒绝；
- `Start` 和 `Stop` 是 `0` 至 `99` 的十进制数，生成链接时格式化为两位数；其他数值必须是十进制无符号整数，不允许符号、单位、小数和溢出；
- 脚本被修改后，新的元数据在 `reload-config`、`SIGHUP` 或重启 supervisor 后生效。

没有任何元数据时使用默认值，但 `Start` 和 `Stop` 没有默认值，不能 `enable`。脚本不可读、Shebang 无效或元数据无法解析时，服务进入 `config-error`，不会使用默认值。

### 4.3 配置项

| 配置项 | 可选值 | 默认值 | 适用范围 | 说明 |
|---|---|---:|---|---|
| `Type` | `oneshot`、`respawn` | `oneshot` | 所有服务 | 服务生命周期类型 |
| `Mode` | `serial`、`parallel` | `parallel` | `oneshot` | 启动调度模式。respawn 始终按 parallel 处理 |
| `Start` | `0` 至 `99` | 无 | enable | 生成两位数 S 链接的顺序 |
| `Stop` | `0` 至 `99` | 无 | enable | 生成两位数 K 链接的顺序 |
| `RestartSec` | `0` 至 `86400` | `0` | respawn | 基础重启等待时间，秒 |
| `StartLimitIntervalSec` | `1` 至 `86400` | `60` | respawn | 启动次数统计窗口 |
| `StartLimitBurst` | `1` 至 `1000` | `5` | respawn | 窗口内允许的实际启动次数 |
| `RespawnResetSec` | `1` 至 `86400` | 同 `StartLimitIntervalSec` | respawn | 服务连续运行达到该时间后，清除退避和启动历史 |
| `ActionTimeoutSec` | `1` 至 `3600` | `30` | 所有动作 | `initial`、`cleanup`、`uninitial`、`reload` 的超时 |
| `StopTimeoutSec` | `1` 至 `3600` | `5` | stop | `stop` 动作本身的超时 |
| `GracefulTimeoutSec` | `1` 至 `3600` | `5` | stop | stop 动作后等待服务自然退出的时间 |
| `TerminateTimeoutSec` | `1` 至 `3600` | `5` | stop | 发送 SIGTERM 后等待进程组退出的时间 |
| `KillTimeoutSec` | `1` 至 `60` | `1` | stop | 发送 SIGKILL 后等待回收的时间 |
| `StartTimeoutSec` | `1` 至 `86400` | `3600` | oneshot | oneshot start 进程的最长运行时间 |
| `Stdout` | `inherit`、`log`、`discard` | `inherit` | 所有进程 | stdout 去向 |
| `Stderr` | `inherit`、`log`、`discard` | `inherit` | 所有进程 | stderr 去向 |

`Type=oneshot` 时出现 respawn 专用项不是错误，只是不生效。`Type=respawn` 与 `Mode=serial` 组合是配置错误，不会被静默改成 `parallel`。

配置错误只影响该服务，不阻止其他服务被发现。配置错误的服务不执行 `initial` 或 `start`，状态为 `config-error`。以下情况都属于配置错误：服务脚本不可读、头部格式错误、重复键或未知键、数值越界或溢出、`Type`/`Mode`/日志值非法、`respawn` 与 `Mode=serial` 组合、enable 时 `Start` 或 `Stop` 缺失或非法。

## 5. 服务发现、启用和排序

### 5.1 S/K 链接

supervisor 扫描 `SERVER_DIR` 发现服务脚本，扫描 `BOOT_DIR` 发现启用链接，只识别：

```text
S<order><name>
K<order><name>
```

- `order` 是两位十进制数 `00` 至 `99`，`<name>` 是合法服务名；
- 条目名称里的服务脚本 `$SERVER_DIR/<name>` 必须存在并通过检查；条目的目标不被读取（§4.2）；目录不是条目，被忽略；
- 同一服务同一阶段出现重复链接属于配置错误：该服务不执行对应阶段，其他服务继续；
- 服务必须同时有有效的 S 和 K 链接才算启用。只有一个的孤立链接被记录，该服务不启动，也不被执行停止动作。

排序：先按 `order` 数值升序，再按 `name` 字节序升序。启动按 S 顺序，退出按 K 顺序，二者各自排序，不是互为逆序。

### 5.2 enable 和 disable

`enable <name>`：

1. 读取并解析脚本头部，校验 `Start` 和 `Stop`；
2. 检查目标 S/K 路径：为空，或已经存在的非目录条目（它已经启用该服务，保持不变）才继续；目录一律拒绝；
3. 确保 `BOOT_DIR` 存在（不存在则创建），先创建临时符号链接（优先相对目标 `../init.d/<name>`，不能解析到普通文件时用绝对目标 `$SERVER_DIR/<name>`），再用原子 `rename` 放到位；
4. 两个链接都成功后才算完成。第二个失败时，删除本次创建的第一个，不改变原有的启用状态。

`disable <name>` 删除该服务的 S/K 条目（任何非目录的文件，符号链接、硬链接、普通文件都算），不删除目录，也不动其他服务的条目。

`enable`/`disable` 只改链接，不自动启动或停止服务，也不触发 `uninitial`。服务从下一次启动或显式的 `start`/`stop` 起按新状态处理。

## 6. 服务脚本

### 6.1 动作

supervisor 这样调用服务脚本：

```text
<service-script> initial
<service-script> start
<service-script> stop
<service-script> cleanup <exit_status> <term_signal>
<service-script> uninitial
<service-script> reload
```

| 动作 | 含义 |
|---|---|
| `initial` | 服务生命周期开始时执行一次，用于准备环境（建目录、挂载等）。respawn 不重复执行 |
| `start` | 服务本体。必须在前台运行；respawn 服务的 start 进程就是被监督的进程 |
| `stop` | 请求运行中的服务优雅退出。运行中才会调用；supervisor 之后会等待，必要时用信号终止进程组 |
| `cleanup` | 清理某一次 start 进程运行留下的状态。**每次 start 进程退出之后都执行**，无论正常退出、崩溃、被 stop 还是被限流前的最后一次退出 |
| `uninitial` | 生命周期结束时执行一次，撤销 `initial` 的效果 |
| `reload` | 服务运行中时由 `systemctl reload` 调用。服务不在运行时，`reload` 改为（重新）启动它，见 §8 |

约定：

- 脚本必须忽略不认识的动作并 `exit 0`（理由见 §3 末尾）；
- 所有动作必须幂等；supervisor 保证同一动作实例不会被并发执行两次；
- `cleanup` 的参数：`exit_status` 是 start 进程正常退出时的 `0..255` 退出码，被信号终止时为 `0`；`term_signal` 是终止信号编号，正常退出时为 `0`；两者不会同时非零；
- 没有创建出进程的情况（spawn 准备失败、脚本检查失败）不调用 `cleanup`；`cleanup` 失败不会为同一实例重复调用；
- `initial`、`stop`、`cleanup`、`uninitial`、`reload` 都是一次性动作进程，不属于 start 进程组，各有独立的超时（`ActionTimeoutSec`、`StopTimeoutSec`）。

### 6.2 环境

动作的环境从空白重新构造，因此不会继承 `LD_PRELOAD`、`LD_LIBRARY_PATH` 等动态链接器控制变量。工作目录固定为 `/`。包含：

```text
PATH=<supervisor 收到的 PATH，没有则 /usr/sbin:/usr/bin:/sbin:/bin>
ROOT_DIR=<root>
IFS=<空格 制表符 换行>
HOME=/
SHELL=/bin/sh
SUPERVISOR_SERVICE=<name>
SUPERVISOR_ACTION=<action>
SUPERVISOR_RUN_ID=<单调递增的 run id>
SUPERVISOR_STATE_DIR=/tmp/supervisor/<name>
SUPERVISOR_PID=<start 进程的 pid；动作与 start 无关联时为空>
SUPERVISOR_PGID=<start 进程组；动作与 start 无关联时为空>
SUPERVISOR_REASON=<startup、reload、restart、stop、shutdown、rate-limit 等>
```

这些变量由服务进程继承给它启动的所有子进程和孙进程。在 wrapper 启动的系统里，`PATH` 是固定的 `/usr/sbin:/usr/bin:/sbin:/bin`，后面追加镜像的 `bin`、`sbin`、`usr/bin`、`usr/sbin`。

`SUPERVISOR_PID` 和 `SUPERVISOR_PGID` 只用于诊断和优雅停止（例如 `kill -TERM "$SUPERVISOR_PID"`），不要把它们当成未经校验的任意 kill 目标。不关联进程时它们是空串而不是 `0`，因为 `kill 0` 会打到整个进程组。

### 6.3 Shebang 和脚本检查

执行任何动作前检查：脚本是普通文件且可执行；前两个字节是 `#!`；解释器是绝对路径，存在、是普通可执行文件，并位于受信任目录之一：

```text
/bin/  /usr/bin/  /sbin/  /usr/sbin/  /usr/java/bin/  /usr/java/usr/bin/
```

不拼接 shell 字符串，动作以参数数组交给 `posix_spawn()`。检查是在打开的文件上做的，但执行仍按路径进行，本版本不防检查与执行之间的文件替换（它不检查所有者和权限，见 §11）。

### 6.4 start 进程和进程组

每个 `start` 实例有独立的进程组：

- 进程组 leader 是 supervisor 直接创建的 start 进程；脚本里 `exec CMD` 之后，仍然是同一个被监督的实例；
- 服务必须保持前台运行，创建的子进程必须留在该进程组内，不得 double-fork 或 `setsid()` 脱离；
- 停止服务时信号发给整个进程组，而不是只发 leader；
- supervisor 回收 leader，并等待进程组里可回收的进程退出。

需要 daemonize 的程序不符合这个模型，必须改成前台运行（如 `-f`、`--foreground`、`--no-daemon`）。

### 6.5 写服务脚本

最小的 respawn 服务：

```sh
#!/bin/sh
# supervisor:Type=respawn
# supervisor:Start=20
# supervisor:Stop=20

case "$1" in
initial) mkdir -p /var/lib/foo || exit 1 ;;
start)   exec /usr/java/usr/sbin/foo --foreground ;;
stop)    [ "${SUPERVISOR_PID:-0}" -gt 1 ] && kill -TERM "$SUPERVISOR_PID" ;;
esac
exit 0
```

要点：

- 脚本必须可执行（`chmod +x`，在 git 里保留），Shebang 用设备上的绝对路径，如 `#!/bin/sh`。内核在 `execve()` 时按设备的文件系统解析它，所以用的是设备自己的 BusyBox，不是镜像里的工具；
- `start` 里用 `exec` 启动守护进程，信号才会直达它；
- 镜像内的路径都要写成设备绝对路径，即以 `/usr/java` 开头，或用环境里的 `$ROOT_DIR`；
- 可写数据放在设备的 tmpfs `/var` 或 `/userconfig` 下，不要放在 `/usr/java`（只读 squashfs）；
- 本仓库的 `smartdns`、`mosquitto`、`openssh-server` 是可参照的例子。Start 序号：10 openssh-server、20 smartdns、30 mosquitto、50 zerotier。

**让一份配置随进程存在：`start` 建立，`cleanup` 撤销。** smartdns 用 iptables 把 LAN 的 53 端口重定向到自己的 8053。规则装在 `start` 里（装完 `exec` smartdns），删除放在 `cleanup`。因为 `cleanup` 在每次 start 退出后都会执行，所以崩溃、`stop`、限流都不会留下指向一个已经没人监听的端口的重定向。规则只在一次 start 实例存续期间存在，不需要依赖 `initial`/`uninitial`。完整实现见 `smartdns/rootfs/etc/init.d/smartdns`，测试见 `smartdns/test.sh`（用假的 `iptables` 和假的 smartdns）。

**`initial`/`uninitial` 的保证。** `initial` 建立的东西，会在每一条使服务不再有进程、也不会再被自动重启的路径上被 `uninitial` 撤销：`stop`/`restart`/关机、`rate-limited`、`cleanup` 失败、start 超时，以及下面这条 respawn 失败的路径。例外：`uninitial` 自己失败，或 supervisor 被 SIGKILL，此时不会调用 `uninitial`。所以 `initial` 应当能清理上一次遗留的状态。

## 7. 启动、调度和失败处理

### 7.1 系统启动

1. 获取单实例锁（`$state/supervisor.lock`）；
2. 初始化状态目录和管理 socket；
3. 扫描并校验服务、配置及 S/K 链接；
4. 按 S 链接顺序处理已启用的服务；
5. 每个服务先执行一次 `initial`，成功后按 `Mode` 执行 `start`；
6. oneshot 服务等待 start 退出，最多 `StartTimeoutSec`；超时后按 §9.1 的 SIGTERM/SIGKILL 流程终止，再执行一次 `cleanup`；
7. respawn 服务成功创建 start 进程后进入监督。

服务**默认全部启用**：镜像生成时，构建系统按每个脚本的 `Start`/`Stop` 头部在镜像的 `etc_ro/rc.d` 里创建 S/K 符号链接，目标是相对路径 `../init.d/<name>`（镜像里从 `etc_ro/rc.d` 解析是 `etc_ro/init.d/<name>`；设备上从 `etc/rc.d` 解析是 `etc/init.d/<name>`，即 supervisor 的 `SERVER_DIR`），`BOOT_DIR` 里能看到。`systemctl disable <name>` 停用服务，`systemctl enable <name>` 重新启用。

单个服务的配置错误、`initial` 失败或 `start` 失败，不会阻止后续服务启动，supervisor 标记为 `degraded`、记录失败的服务并继续。只有这些错误会让 supervisor 不进入运行状态：单实例锁获取失败、管理 socket 创建失败、状态目录无法初始化、supervisor 自身无法继续工作的内部错误。

### 7.2 串行与并行

- `Mode=serial`（只适用于 oneshot）：当前服务的 `initial` 和 `start` 完成之后才处理下一个 S 链接；
- `Mode=parallel` 的 oneshot：启动动作放入后台，调度器继续处理后续服务；
- respawn 服务总是后台监督；
- 同一服务的 `initial` 先于它的 `start`；同一服务任何时刻最多有一个受管 start 实例；
- S 顺序只决定任务提交顺序，不表示业务 readiness。supervisor 不会等待端口、网络连接或自定义健康检查。

### 7.3 失败策略

| 阶段 | 当前服务结果 | 后续服务 | 系统状态 |
|---|---|---|---|
| 配置解析 | `config-error` | 继续 | `degraded` |
| Shebang 检查 | `start-failed` | 继续 | `degraded` |
| `initial` | `start-failed`，原因 `initial failed`/`initial timeout` | 继续 | `degraded` |
| oneshot `start` | `completed` 或 `start-failed`，记录退出码 | 继续 | 成功 `running`，失败 `degraded` |
| respawn 首次 `start` spawn | `running` 或 `start-failed` | 继续 | 成功 `running`，失败 `degraded` |
| `cleanup` | `cleanup-failed`，不自动重启 | 继续 | `degraded` |
| `uninitial` | `failed` | 继续 | `degraded` |

`initial` 成功之后即使 `start` 失败，也会执行一次 `uninitial`。`cleanup` 失败时禁止自动 respawn，服务保持 `cleanup-failed`，需要管理员显式 `start` 或 `reload` 才能恢复。

## 8. Respawn、限流和退避

### 8.1 启动次数

`StartLimitBurst=5` 表示在 `StartLimitIntervalSec` 的滑动窗口内最多允许 5 次实际创建的 start 进程（含首次）。使用 `CLOCK_MONOTONIC` 记录每次成功 `posix_spawn()` 的时间戳：

1. 下一次 spawn 前删除窗口外的时间戳；
2. 剩余数量大于等于 `StartLimitBurst`，服务进入 `rate-limited`，不创建新进程，也不再自动恢复；
3. 只有 `posix_spawn()` 成功才记录新时间戳。参数错误、脚本检查失败、解释器不可用这类没有创建出进程的错误不计入；
4. spawn 成功但服务立刻退出，仍计为一次启动；
5. `start`、`restart`、`reload` 命令清除时间戳、退避计数和 `rate-limited` 状态；
6. 服务连续运行达到 `RespawnResetSec` 后，在该实例退出时清除启动历史和退避计数；
7. 管理员 `stop` 和系统退出引起的进程退出，不计入下一次 respawn。

### 8.2 退出、清理与重启

respawn 服务的 start 实例退出后，按这个顺序处理：

1. 回收 start 进程，记录退出码或终止信号；
2. 调用一次 `cleanup`；
3. `cleanup` 失败：进入 `cleanup-failed`，禁止自动重启；
4. 已收到 stop 或系统退出请求：不 respawn，调用 `uninitial`；
5. 检查启动限流。超限时调用 `uninitial`（原因 `rate-limit`），状态为 `rate-limited`；
6. 允许重启则计算等待时间，到时再执行 `start`（不重复 `initial`）。等待期间收到 `stop` 则取消定时器。

自然退出、非零退出和非管理员信号退出默认都会触发 respawn，前提是未被限流且 `cleanup` 成功。管理员 `stop`、系统退出和 `disable` 不触发 respawn。

等待期间的 respawn 如果最终没有创建出进程，此后没有任何机制会重试，也就没有人调用 `uninitial`。这种情况下 supervisor 立即对该服务调用一次 `uninitial`，使 `initial` 建立的东西不会留在没有进程的服务身后。原状态仍然可见：

- spawn 失败：状态保持 `start-failed`，原因记录 spawn 的错误；
- 等待期间服务被 `disable`：状态为 `disabled`，不创建新实例；
- `uninitial` 自己失败：状态为 `failed`。

### 8.3 重启延迟和指数退避

```text
等待时间 = max(RestartSec * 1000, backoff_delay_ms)
```

退避序列：`10 ms, 20 ms, 40 ms, 80 ms, 160 ms, 200 ms, 200 ms, ...`，上限 200 ms。服务连续运行达到 `RespawnResetSec` 后清零；`RestartSec=0` 时仍然有毫秒级退避。所以默认参数下，一个一启动就崩溃的服务大约一秒内就会用完 5 次启动额度，进入 `rate-limited`。

## 9. 停止、退出

### 9.1 管理员 stop

`stop <name>` 是同步命令：

1. 标记服务为 `stopping`，取消待执行的 respawn 定时器；
2. 有运行中的 start 实例则调用一次 `stop` 动作，最多等 `StopTimeoutSec`；
3. `stop` 动作失败或超时，继续等待进程自然退出；
4. 等待超过 `GracefulTimeoutSec` 仍未退出，向 start 进程组发 SIGTERM，再等 `TerminateTimeoutSec`；
5. 仍未退出则发 SIGKILL，最多等 `KillTimeoutSec` 回收 leader；
6. 调用一次 `cleanup`；
7. 调用一次 `uninitial`（对本生命周期成功执行过 `initial` 的服务）；
8. 更新状态并返回。

服务处于 respawn 等待阶段、没有运行中的实例时，取消定时器，不调用 `stop`，直接 `uninitial`。重复 `stop` 是幂等的：已经停止的服务返回成功，不再调用任何动作。SIGKILL 之后仍有无法回收的后代进程时，状态为 `orphaned`，记录 PID/PGID 并返回失败，不会为了继续而误杀不属于该服务的进程。

### 9.2 系统退出

收到 SIGTERM 或 SIGINT 后：

1. 停止接受新的 start、reload、enable 和 respawn 请求，取消所有待执行的 respawn；
2. 按 K 链接顺序逐个处理服务：有运行实例的执行 stop、等待、SIGTERM、SIGKILL、`cleanup`，然后对做过 `initial` 的服务执行 `uninitial`；
3. 某个服务停止失败，仍继续处理后续 K 链接；
4. 全部处理完后关闭 socket、释放单实例锁。

退出阶段严格按 K 顺序串行，不受服务配置里 `Mode=parallel` 影响。

### 9.3 信号和进程回收

信号处理函数只向自管道写入事件，不做文件操作、日志、`malloc`、`waitpid` 或执行服务脚本。主事件循环统一处理：`SIGCHLD`（回收子进程，产生退出事件）、`SIGTERM`/`SIGINT`（系统退出）、`SIGHUP`（只重新加载服务头部配置，等价于 `reload-config`，不退出）、管理 socket 请求。

同一服务的退出、stop、reload 和 respawn 在同一个事件循环里串行裁决。每个 start 实例有唯一的 `run_id`，迟到的 `SIGCHLD` 不会影响新实例。同时收到多个事件时优先级为：

```text
系统退出 > 管理员 stop/restart > 配置禁用 > reload > 管理员 start > 自动 respawn
```

## 10. 管理命令

### 10.1 systemctl 客户端

```text
systemctl [--socket PATH] COMMAND [SERVICE]
```

命令：`enable disable start stop restart reload reload-config status help`。同一个可执行文件以 `systemctl` 为名启动（镜像里 `sbin/systemctl` 是 `sbin/supervisor` 的硬链接）时，它向守护进程发一条请求，打印响应消息，并以响应的返回码作为退出状态。命令和服务名必须是合法名称（不含空白），保证请求格式不会被拆分。

**权限。** socket 由运行 supervisor 的用户创建，权限 `0600`；supervisor 另外读取连接对端的凭据（`SO_PEERCRED`），uid 既不是 `0` 也不是 supervisor 自己的 euid 的请求一律拒绝，返回码 `7`。对守护进程来说 `help` 请求也不例外。**例外：`systemctl help [COMMAND]` 由客户端自己回答，不连接守护进程，所以任何用户都可以运行，守护进程没起来时也能用。**

### 10.2 协议和返回码

单行请求、单行响应，不经过 shell：

```text
<request-id> <command> [argument]
<request-id> <result-code> <state> <message>
```

| 返回码 | 含义 |
|---:|---|
| `0` | 请求完成且动作成功 |
| `1` | 参数错误或服务不存在 |
| `2` | 配置或安全检查错误 |
| `3` | 服务动作失败 |
| `4` | 动作或等待超时 |
| `5` | 当前状态不允许该操作 |
| `6` | supervisor 正在退出，或管理接口不可用（客户端连不上时也是 `6`） |
| `7` | 权限不足：调用者既不是 root，也不是运行 supervisor 的用户 |

`start`、`stop`、`reload` 是同步命令，“成功”只表示规定的动作和进程状态转换已完成，不表示业务协议已经 ready。

### 10.3 各命令

**`enable <name>` / `disable <name>`**：见 §5.2。已运行的服务不受影响；需要立即停止就另外执行 `stop`。

**`start <name>`**：服务必须存在且配置有效；清除限流、启动历史和退避状态；已在运行则返回成功且不创建第二个实例；已经 `initial` 过但没有运行实例的，直接 `start`，不重复 `initial`；尚未 `initial` 的先 `initial`，成功后再 `start`；`start` 失败时调用一次 `uninitial`，返回动作失败。

**`stop <name>`**：见 §9.1。优先于待执行的 respawn、reload 和自动恢复。

**`restart <name>`**：先 `stop` 再 `start`。`stop` 阶段失败或超时则不执行 `start`；成功后完成 `cleanup`、`uninitial`，再重新 `initial`；清除限流、启动历史和退避状态。

**`reload <name>`**：
- 运行中：执行一次 `reload` 动作并等待完成。成功则保留当前实例和限流历史；失败则保留当前实例并返回动作失败，不自动重启；
- 处于 `rate-limited`、`stopped`，或已 `initial` 但没有运行实例：先清除限流状态，再启动（尚未 `initial` 的先 `initial`）；`reload` 不重复执行成功的 `initial`；
- 如果服务想用信号重载，在 `reload` 动作里自己给 `SUPERVISOR_PID` 发信号。supervisor 不会猜测服务的重载信号。

**`reload-config`（及 `SIGHUP`）**：重新扫描服务脚本和链接。这是事务性的：任何一个已启用的服务配置无效，都会保留先前的配置、状态和运行实例，返回配置错误并把系统标记为 `degraded`。配置变化不会自动作用到运行中的进程，需要 `reload` 或 `restart`。

**`status <name>`**：只读，不刷新配置、不启动服务、不清除限流。输出单行 `key=value`：

```text
smartdns type=respawn state=running run_id=16 pid=1234 pgid=1234 start_count=1 window_start=... next_restart=0 last_exit=0 last_signal=0 reason=-
```

状态枚举：

| 状态 | 含义 |
|---|---|
| `disabled` | 没有有效的 S/K 启用链接 |
| `config-error` | 配置或链接错误 |
| `stopped` | 没有运行实例，未初始化 |
| `initializing` | 正在执行 `initial` |
| `initialized` | `initial` 成功，当前没有 start 实例（respawn 等待重启时也是这个状态） |
| `starting` | 正在创建 start 实例 |
| `running` | respawn 实例存在，或 oneshot 尚未退出 |
| `completed` | oneshot 正常结束并完成 `cleanup` |
| `start-failed` | start 未成功启动或失败 |
| `cleanup-failed` | `cleanup` 失败，禁止自动重启 |
| `rate-limited` | 超过启动限额 |
| `stopping` | 正在执行 `stop` 或终止进程组 |
| `uninitializing` | 正在执行 `uninitial` |
| `failed` | 发生无法自动恢复的错误（如 `uninitial` 失败） |
| `orphaned` | 进程组中仍有无法回收的进程 |

**`help`**：`systemctl help` 列出所有命令，`systemctl help <command>` 说明某个命令，`-h`/`--help` 是别名；未知命令返回参数错误。

## 11. 安全

- 本版本**不检查**目录和文件的所有者与写权限；`SERVER_DIR` 不存在时拒绝启动。镜像构建时已去掉 group/other 写权限（顶层 Makefile 的 `drop group/other write permission` 步骤）；
- 服务名、链接名、序号和命令参数按白名单校验，禁止路径穿越；
- enable/disable 只操作名字匹配 `S/K<NN><name>` 的非目录条目；
- 管理命令不经过 shell；
- 管理 socket 只允许 root 和运行 supervisor 的用户访问（文件权限 `0600` 加对端凭据校验）；
- 动作的环境从空白重建，不继承 `LD_*` 等变量；
- stop/SIGTERM/SIGKILL 只针对 supervisor 自己创建的进程组；
- 配置重新加载失败时保留上一次有效配置，不使用部分解析的结果。

## 12. 日志

supervisor 自己的日志写到 stderr（在设备上由 wrapper 继承自 `osgid`），格式：

```text
[epoch秒] 级别 service=<名字> run_id=<n> action=<动作> pid=<pid> pgid=<pgid> 消息
```

服务进程的 stdout/stderr 默认继承 supervisor 的文件描述符，不经过有限容量的内部 pipe，避免日志管道无人读取时阻塞服务。`discard` 指向 `/dev/null`。

## 13. 已知限制

- **`Stdout=log` / `Stderr=log` 目前不生效。** 代码里写入 `<日志目录>/<name>.log`（单文件超过 256 KiB 时保留一个 `.1` 备份）的逻辑存在，但日志目录没有被设置，实际会退回到 `inherit`。需要把输出落盘的服务，目前请在脚本里自行重定向。
- `Mode=parallel` 的 oneshot 启动是后台异步任务，由主事件循环监督。supervisor 不提供 readiness 或超出 S 链接提交顺序的依赖排序。
- 不提供 readiness 通知、依赖图、cgroup 和跨重启的状态持久化。
- 停止和超时处理保证回收 start 的 leader。服务留下的、脱离进程组的后代进程可能使服务进入 `orphaned`；没有基于 cgroup 的后代清理。
- supervisor 被 SIGKILL、断电或内核崩溃后，不会自动清理服务进程和 `initial`/`start` 建立的状态（如防火墙规则）。新的 supervisor 实例通过 `flock` 防止并发，但不会重新接管旧进程。需要这种保证时应增加 cgroup 或类似的内核级绑定。
- `scan_services()` 在 `reload-config`、`enable`、`disable` 时会按链接状态重置非运行服务的状态显示（例如 `rate-limited` 会显示为 `stopped`）。
- 服务脚本的检查和执行之间没有防替换保护（§6.3）。

## 14. 参考

本文只借鉴概念和边界，不要求兼容这些项目的接口：

- [OpenWrt procd 文档](https://git.openwrt.org/web/tree/docs/procd.txt)：服务管理、实例、进程监督和 respawn 参数的组织方式。
- [OpenWrt procd init scripts 指南](https://openwrt.org/docs/guide-developer/procd-init-scripts)：服务动作、实例参数、stdout/stderr、respawn 和 reload 的描述方式。
- [BusyBox inittab 示例](https://git.busybox.net/busybox/tree/examples/inittab)：`sysinit`、`wait`、`once`、`respawn`、`shutdown` 等启动阶段动作。
